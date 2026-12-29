//! WCH USBHD/USBHS device backend
//!

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.usb_dev);

const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const usb = microzig.core.usb;
const types = usb.types;
const descriptor = usb.descriptor;
const usb_detach = @import("usb_detach.zig");

pub const USBHD_MAX_ENDPOINTS_COUNT = 16;

const max_buffer_pool_size = USBHD_MAX_ENDPOINTS_COUNT * 2 * 512 + 64;

/// The USBHS settle interval, in microseconds ("USBHS settle rule" in
/// docs/design/usb-device.md). Provisional and unmeasured: the USBHS SETUP_ACT-to-bytes
/// probe replaces it with its longest measured delay between SETUP_ACT and the SETUP's
/// DMA write, in either order, plus margin.
const usbhs_ep0_settle_us = 20;

/// HAL time for the settle wait: the selected SysTick or TIM2 counter, never a loop count.
/// The host tests model it.
const settle_clock = if (@import("builtin").is_test) struct {
    const Deadline = @TypeOf(test_settle_clock).Deadline;

    fn is_running() bool {
        return test_settle_clock.is_running();
    }

    fn get_ticks() u64 {
        return test_settle_clock.get_ticks();
    }

    fn deadline() Deadline {
        return test_settle_clock.tick_deadline_after_us(usbhs_ep0_settle_us);
    }
} else struct {
    const hal_time = @import("time.zig");
    const Deadline = @import("systick_deadline.zig").TickDeadline;

    fn is_running() bool {
        return hal_time.is_running();
    }

    fn get_ticks() u64 {
        return hal_time.get_ticks();
    }

    fn deadline() Deadline {
        return hal_time.tick_deadline_after(.from_us(usbhs_ep0_settle_us));
    }
};

/// The end of a settle interval that starts now, or null when HAL time is not running.
fn settle_deadline() ?settle_clock.Deadline {
    if (!settle_clock.is_running()) return null;
    return settle_clock.deadline();
}

/// Waits until `deadline` has passed. False when there is no deadline or HAL time stops
/// during the wait: that is a failed guard, and nothing is served without the wait.
fn settle(deadline: ?settle_clock.Deadline) bool {
    const end = deadline orelse return false;
    while (settle_clock.is_running()) {
        end.check(settle_clock.get_ticks()) catch return true;
    }
    return false;
}

/// Physical-layer USB setup (placeholder for API compatibility with USBD).
/// USBHS pins are fixed by the peripheral and not configurable.
pub const Setup = struct {};

pub const Config = struct {
    max_endpoints_count: comptime_int = USBHD_MAX_ENDPOINTS_COUNT,

    prefer_high_speed: bool = true,

    /// Static buffer pool in SRAM, bump-allocated
    buffer_bytes: comptime_int = max_buffer_pool_size,

    /// not implemented yet
    use_interrupts: bool = false,

    /// Whether `ep_retire` retires a CDC session in place where it can, instead of
    /// stopping the function at every call. Defaults to `in_place_retirement`.
    retire_in_place: bool = in_place_retirement,
};

/// Whether USBHS's in-place session retirement is selected by default. Hardware tests
/// H21 and H22 pass on this controller at both speeds ("WCH retirement without a fence"
/// in docs/design/usb-device.md).
pub const in_place_retirement = true;

const Regs = peripherals.USBHS;

// The host model implements write-one-to-clear poll flags and backs endpoint configuration.
const PollRegs = if (@import("builtin").is_test) &test_poll_regs else Regs;
const TestFlags = packed struct(u8) {
    RB_UIF_BUS_RST__RB_UIF_DETECT: u1 = 0,
    RB_UIF_TRANSFER: u1 = 0,
    RB_UIF_SUSPEND: u1 = 0,
    RB_UIF_HST_SOF: u1 = 0,
    RB_UIF_FIFO_OV: u1 = 0,
    // Match the generated register default so omitted writes are visible.
    RB_UIF_SETUP_ACT: u1 = 1,
    reserved: u2 = 0,
};
const TestStatus = packed struct(u8) {
    MASK_UIS_H_RES__MASK_UIS_ENDP: u4 = 0,
    MASK_UIS_TOKEN: u2 = 0,
    reserved: u2 = 0,
};
var test_poll_regs: struct {
    ep0_dma: Reg_U32 = .{ .raw = 0 },
    USB_CTRL: microzig.mmio.Mmio(packed struct(u8) {
        RB_UC_DMA_EN: u1 = 0,
        RB_UC_CLR_ALL: u1 = 0,
        RB_UC_RST_SIE: u1 = 0,
        RB_UC_INT_BUSY: u1 = 0,
        RB_UC_DEV_PU_EN: u1 = 0,
        RB_UC_SPEED_TYPE: u2 = 0,
        RB_UC_HOST_MODE: u1 = 0,
    }) = .{ .raw = 0 },
    UHOST_CTRL: microzig.mmio.Mmio(packed struct(u8) {
        RB_UH_TX_BUS_RST: u1 = 0,
        bUH_TX_BUS_SUSPENDRB_UH_TX_BUS_SUSPEND: u1 = 0,
        RB_UH_TX_BUS_RESUME: u1 = 0,
        RB_UH_REMOTE_WKUP: u1 = 0,
        RB_UH_PHY_SUSPENDM: u1 = 0,
        RB_UH_SOF_FREE: u1 = 0,
        RB_UH_SOF_EN: u1 = 0,
        reserved: u1 = 0,
    }) = .{ .raw = 0 },
    USB_INT_EN: microzig.mmio.Mmio(packed struct(u8) {
        RB_UIE_BUS_RST__RB_UIE_DETECT: u1 = 0,
        RB_UIE_TRANSFER: u1 = 0,
        RB_UIE_SUSPEND: u1 = 0,
        RB_UIE_HST_SOF: u1 = 0,
        RB_UIE_FIFO_OV: u1 = 0,
        RB_U_1WIRE_MODE: u1 = 0,
        reserved: u1 = 0,
        RB_UIE_DEV_NAK: u1 = 0,
    }) = .{ .raw = 0 },
    USB_INT_FG: struct {
        pending: TestFlags = .{ .RB_UIF_SETUP_ACT = 0 },
        reads_until_setup: u4 = 0,
        setup_on_read: ?struct { dma: *[8]u8, bytes: [8]u8 } = null,
        setup_on_transfer_clear: ?struct { dma: *[8]u8, bytes: [8]u8 } = null,
        // A SETUP received just before a SETUP_ACT clear lands: the clear erases its latch.
        setup_on_setup_clear: ?struct { dma: *[8]u8, bytes: [8]u8 } = null,
        rx_response_at_transfer_release: ?u2 = null,
        tx_response_at_transfer_release: ?u2 = null,
        /// Reads since the test last cleared it: a stopped controller is not read.
        reads: usize = 0,
        /// Runs just before the `nth` read from the arming: a latch the test places
        /// between the HAL's reads.
        before_read: ?struct { nth: u32 = 1, action: *const fn () void } = null,

        fn read(self: *@This()) TestFlags {
            self.reads += 1;
            if (self.before_read) |*hook| {
                hook.nth -= 1;
                if (hook.nth == 0) {
                    const action = hook.action;
                    self.before_read = null;
                    action();
                }
            }
            if (self.reads_until_setup != 0) {
                self.reads_until_setup -= 1;
                if (self.reads_until_setup == 0) self.pending.RB_UIF_SETUP_ACT = 1;
                if (self.reads_until_setup == 0) {
                    if (self.setup_on_read) |setup| setup.dma.* = setup.bytes;
                    self.setup_on_read = null;
                }
            }
            return self.pending;
        }

        fn write(self: *@This(), clear: TestFlags) void {
            if (clear.RB_UIF_SETUP_ACT != 0) {
                if (self.setup_on_setup_clear) |setup| {
                    setup.dma.* = setup.bytes;
                    self.pending.RB_UIF_SETUP_ACT = 1;
                    self.setup_on_setup_clear = null;
                }
            }
            if (clear.RB_UIF_TRANSFER != 0) {
                if (self.setup_on_transfer_clear) |setup| {
                    setup.dma.* = setup.bytes;
                    self.pending.RB_UIF_SETUP_ACT = 1;
                    self.setup_on_transfer_clear = null;
                }
            }
            if (clear.RB_UIF_TRANSFER != 0) {
                self.rx_response_at_transfer_release = EP_Regs[0].UEP_RX_CTRL.read().RES;
                self.tx_response_at_transfer_release = EP_Regs[0].UEP_TX_CTRL.read().RES;
            }
            self.pending = @bitCast(@as(u8, @bitCast(self.pending)) & ~@as(u8, @bitCast(clear)));
        }
    } = .{},
    USB_INT_ST: microzig.mmio.Mmio(TestStatus) = .{ .raw = 0 },
    USB_DEV_AD: microzig.mmio.Mmio(packed struct(u8) {
        MASK_USB_ADDR: u7 = 0,
        reserved: u1 = 0,
    }) = .{ .raw = 0 },
    UEP_CONFIG__UHOST_CTRL: Reg_U32 = .{ .raw = 0 },
    UEP_TYPE: Reg_U32 = .{ .raw = 0 },
    rx_dma: [15]Reg_U32 = @splat(.{ .raw = 0 }),
    tx_dma: [15]Reg_U32 = @splat(.{ .raw = 0 }),
    max_len_words: [32]Reg_U16 = @splat(.{ .raw = 0 }),
    /// Runs just before the `nth` sample of the EP0 buffer (counted from the arming): a
    /// DMA write or a latch the test places between the HAL's reads.
    before_sample: ?struct { nth: u32 = 1, action: *const fn () void } = null,
    /// Runs once, right after the next write that sets EP0 TX to ACK.
    after_ep0_tx_ack: ?*const fn () void = null,
    /// STALL writes to either EP0 direction.
    ep0_stalls: usize = 0,

    fn sample(self: *@This()) void {
        if (self.before_sample) |*hook| {
            hook.nth -= 1;
            if (hook.nth != 0) return;
            const action = hook.action;
            self.before_sample = null;
            action();
        }
    }

    fn wrote_ep0(self: *@This(), dir: types.Dir, res: u2) void {
        if (res == RES_STALL) self.ep0_stalls += 1;
        if (dir == .in and res == RES_ACK) {
            if (self.after_ep0_tx_ack) |action| {
                self.after_ep0_tx_ack = null;
                action();
            }
        }
    }
} = .{};

/// The host model of HAL time behind the settle wait: the counter advances by one tick,
/// one microsecond, each time it is read, however fast the loop reading it turns.
var test_settle_clock: struct {
    running: bool = true,
    ticks: u64 = 0,
    /// Runs just before the `nth` read of the counter (counted from the arming).
    on_read: ?struct { nth: u32 = 1, action: *const fn () void } = null,

    const Deadline = struct {
        start: u64,
        budget: u64,

        pub fn check(self: Deadline, current: u64) error{Timeout}!void {
            if (current -% self.start >= self.budget) return error.Timeout;
        }
    };

    fn is_running(self: *@This()) bool {
        return self.running;
    }

    fn get_ticks(self: *@This()) u64 {
        if (self.on_read) |*hook| {
            hook.nth -= 1;
            if (hook.nth == 0) {
                const action = hook.action;
                self.on_read = null;
                action();
            }
        }
        const now = self.ticks;
        self.ticks += 1;
        return now;
    }

    /// As `time.tick_deadline_after`: the interval in whole ticks, plus one.
    fn tick_deadline_after_us(self: *@This(), us: u64) Deadline {
        return .{ .start = self.get_ticks(), .budget = us + 1 };
    }
} = .{};

const EP_State = struct {
    buf: []align(4) u8 = &[_]u8{},
    // OUT:
    rx_armed: bool = false,
    rx_armed_toggle: u2 = TOG_DATA0,
    rx_limit: u16 = 0,
    rx_last_len: u16 = 0, // valid until ep_readv() consumes it
    // IN:
    tx_busy: bool = false,
};

fn PerEndpointArray(comptime N: comptime_int) type {
    return [N][2]EP_State; // [ep][dir]
}

fn epn(ep: types.Endpoint.Num) u4 {
    return @backingInt(ep);
}
fn speed_type(comptime cfg: Config) u2 {
    if (!cfg.prefer_high_speed) return 0; // FS
    return 1;
}

// --- USBHD token encodings ---
const TOKEN_OUT: u2 = 0;
const TOKEN_SOF: u2 = 1;
const TOKEN_IN: u2 = 2;
const TOKEN_SETUP: u2 = 3;

// --- endpoint response encodings ---
const RES_ACK: u2 = 0;
const RES_NAK: u2 = 2;
const RES_STALL: u2 = 3;

const TOG_DATA0: u2 = 0;
const TOG_DATA1: u2 = 1;

fn toggle_next(tog: u2) u2 {
    return if (tog == TOG_DATA0) TOG_DATA1 else TOG_DATA0;
}

// We use offset-based access for per-EP regs to keep helpers compact.
const Reg_U32 = microzig.mmio.Mmio(packed struct(u32) { v: u32 = 0 });
const Reg_U16 = microzig.mmio.Mmio(packed struct(u16) { v: u16 = 0 });
pub const RegCtrl = microzig.mmio.Mmio(packed struct(u8) {
    RES: u2 = 0,
    _reserved0: u1 = 0,
    TOG: u2 = 0,
    AUTO: bool = false,
    _reserved1: u2 = 0,
});

// RX DMA: 0x20 + (ep-1)*4  (EP1..EP15)
// EP0 has its own dedicated DMA reg.
const EP0_DMA: *Reg_U32 = if (@import("builtin").is_test) &test_poll_regs.ep0_dma else @ptrFromInt(0x4002341c);
const UEP_RX_DMA: *volatile [15]Reg_U32 = if (@import("builtin").is_test) &test_poll_regs.rx_dma else @ptrFromInt(0x40023420);
const UEP_TX_DMA: *volatile [15]Reg_U32 = if (@import("builtin").is_test) &test_poll_regs.tx_dma else @ptrFromInt(0x4002345c);
// CH32FV2x_V3x RM Table 22-2 and §22.2.2.4: 16-bit receive limits, spaced
// four bytes apart, for endpoints 0 through 15.
const UEP_MAX_LEN: *volatile [16]extern struct {
    limit: Reg_U16,
    padding: u16,
} = if (@import("builtin").is_test) @ptrCast(&test_poll_regs.max_len_words) else @ptrFromInt(0x40023498);
const EP_Regs: *volatile [16]extern struct {
    UEP_T_LEN: Reg_U16,
    UEP_TX_CTRL: RegCtrl,
    UEP_RX_CTRL: RegCtrl,
} = if (@import("builtin").is_test) @ptrCast(&microzig.testing_io.hs_ep_regs) else @ptrFromInt(0x400234d8);

/// Data endpoint TX_CTRL and RX_CTRL writes, counted by the host tests.
var test_data_ctrl_writes: u32 = 0;

fn set_tx_ctrl(ep: u4, res: u2, tog: u2, auto: bool) void {
    // [1:0]=RES, [4:3]=TOG, [5]=AUTO
    const tx_ctrl: *volatile RegCtrl = &EP_Regs[ep].UEP_TX_CTRL;
    tx_ctrl.write(.{
        .RES = res,
        .TOG = tog,
        .AUTO = auto,
    });
    if (@import("builtin").is_test and ep != 0) test_data_ctrl_writes += 1;
    if (@import("builtin").is_test and ep == 0) test_poll_regs.wrote_ep0(.in, res);
}
fn set_rx_ctrl(ep: u4, res: u2, tog: u2, auto: bool) void {
    // std.log.debug("ch32: set_rx_ctrl ep={} res={} tog={} auto={}", .{ ep, res, tog, auto });
    const ctrl: *volatile RegCtrl = &EP_Regs[ep].UEP_RX_CTRL;
    ctrl.write(.{
        .RES = res,
        .TOG = tog,
        .AUTO = auto,
    });
    if (@import("builtin").is_test and ep != 0) test_data_ctrl_writes += 1;
    if (@import("builtin").is_test and ep == 0) test_poll_regs.wrote_ep0(.out, res);
}

fn current_rx_tog(ep: u4) u2 {
    const rx_ctrl: *volatile RegCtrl = &EP_Regs[ep].UEP_RX_CTRL;
    return rx_ctrl.read().TOG;
}
fn current_tx_tog(ep: u4) u2 {
    const tx_ctrl: *volatile RegCtrl = &EP_Regs[ep].UEP_TX_CTRL;
    return tx_ctrl.read().TOG;
}

/// Copies the start of EP0's DMA buffer with volatile reads: the SIE writes it, and a
/// plain read lets the compiler merge or reorder the guard's two samples.
fn sample_ep0(dst: []u8, buf: []align(4) const u8) void {
    if (@import("builtin").is_test) test_poll_regs.sample();
    const src: [*]const volatile u8 = buf.ptr;
    for (dst, 0..) |*b, i| b.* = src[i];
}

/// The guard's second sample: whether EP0's DMA buffer still starts with `snapshot`.
fn ep0_matches(snapshot: []const u8, buf: []align(4) const u8) bool {
    if (@import("builtin").is_test) test_poll_regs.sample();
    const src: [*]const volatile u8 = buf.ptr;
    for (snapshot, 0..) |b, i| if (src[i] != b) return false;
    return true;
}

fn nak_ep0_out_if_setup_pending() bool {
    if (PollRegs.USB_INT_FG.read().RB_UIF_SETUP_ACT == 0) return false;
    set_rx_ctrl(0, RES_NAK, current_rx_tog(0), false);
    return true;
}

fn publish_ep0_out_ack(tog: u2) bool {
    // The caller has just checked SETUP_ACT. Recheck after publishing ACK
    // because the SIE can accept SETUP between the flag read and RX write.
    set_rx_ctrl(0, RES_ACK, tog, false);
    return !nak_ep0_out_if_setup_pending();
}

fn arm_ep0_out(tog: u2) void {
    if (!nak_ep0_out_if_setup_pending()) _ = publish_ep0_out_ack(tog);
}

fn pause_ep0_out() @TypeOf(EP_Regs[0].UEP_RX_CTRL.read()) {
    const rx = EP_Regs[0].UEP_RX_CTRL.read();
    set_rx_ctrl(0, RES_NAK, rx.TOG, false);
    return rx;
}

/// Polled USBHS device backend for the MicroZig core USB controller.
pub fn Polled(comptime _: Setup, comptime cfg: Config) type {
    comptime {
        if (cfg.max_endpoints_count < 1)
            @compileError("USBHD max_endpoints_count must include endpoint 0");
        if (cfg.max_endpoints_count > USBHD_MAX_ENDPOINTS_COUNT)
            @compileError("USBHD max_endpoints_count cannot exceed 16");
        if (cfg.buffer_bytes < 128)
            @compileError("USBHD buffer_bytes must be at least 128");
        if (cfg.use_interrupts)
            @compileError("USBHD interrupt-driven operation is not supported");
    }

    return struct {
        const Self = @This();

        pub const device_capabilities: usb.DeviceCapabilities = .{
            .max_supported_bcd_usb = .v2_00,
            .max_packet_size0 = 64,
            // USB 2.0 §5.8.3. The PHY speed selection uses the same config.
            .max_packet_size = if (cfg.prefer_high_speed) 512 else 64,
        };

        comptime {
            usb.validate_device(Self);
        }

        const vtable: usb.DeviceInterface.VTable = .{
            .ep_writev = ep_writev,
            .ep_readv = ep_readv,
            .ep_listen = ep_listen,
            .ep_open = ep_open,
            .ep_close_all = ep_close_all,
            .control_out_data = true,
            .set_address = set_address,
            .ep0_current = ep0_current,
            .ep_retire = ep_retire,
        };

        endpoints: PerEndpointArray(cfg.max_endpoints_count),
        control: usb.ControlRequest = .{},
        /// Set when a SETUP is dispatched; cleared when its transfer completes, stalls,
        /// is retired or a bus reset ends it. EP0 accepts nothing outside it.
        ep0_owned: bool = false,
        /// Set when a completed control read leaves its status-OUT retry arm at
        /// ACK; cleared by the next SETUP, a retirement or a bus reset.
        ep0_status_retry: bool = false,
        discard_ep0_setup: bool = false,
        setup_data_transfer: enum { inactive, watching, retire } = .inactive,
        /// The PID the next EP0 data OUT packet of a control write is armed with.
        ep0_rx_pid: u2 = TOG_DATA1,
        /// The length core listens for, while one EP0 data packet is armed.
        ep0_listen: ?u16 = null,
        /// The guarded copy of one EP0 data packet, and its length until `ep_readv` takes it.
        ep0_rx: [64]u8 = undefined,
        ep0_rx_len: ?u16 = null,
        // USB DMA addresses must be 4-byte aligned.
        pool: [cfg.buffer_bytes]u8 align(4) = undefined,

        buffer_pool: []align(4) u8,

        /// Set while the function is stopped after `ep_retire` or `submission_fault`: `poll`
        /// touches nothing until the hold ends, then runs `init` again.
        detached: ?usb_detach.Hold = null,
        /// `submission_fault` stopped the function under a configuration that core still
        /// holds: the fresh attachment tells core through `on_bus_reset` before anything else.
        core_stale: bool = false,

        interface: usb.DeviceInterface,

        /// Also the fresh start after a controlled detach: every field, the interface and
        /// the DMA pool start over, and the hardware latches are consumed under SIE reset
        /// and CLR_ALL before the pull-up is enabled.
        pub fn init(self: *Self) void {
            log.info("USBHS init starting", .{});
            // USBHS cannot withdraw an armed bulk IN, and its OUT tripwire stops the
            // function, so `ep_retire` can end a session by controlled detach.
            self.interface = .{ .vtable = &vtable, .retire_by_detach = true };
            self.endpoints = @splat(@splat(.{}));
            self.control = .{};
            self.ep0_owned = false;
            self.ep0_status_retry = false;
            self.discard_ep0_setup = false;
            self.setup_data_transfer = .inactive;
            self.reset_ep0_data();
            self.detached = null;
            self.core_stale = false;
            // The settle wait of the control-write guard needs HAL time; `init` returns no
            // error, and the controlled detach already requires HAL time before USB init.
            if (!settle_clock.is_running()) @panic("USBHS needs HAL time running before init");
            @memset(self.pool[0..64], 0x7e);
            @memset(self.pool[64..], 0);

            self.buffer_pool = @alignCast(self.pool[64..]);

            usbhs_hw_init();

            // EP0 is required; open OUT then IN (or vice versa), we will share buffer.
            self.interface.ep_open(&.{
                .endpoint = .out(.ep0),
                .max_packet_size = .from(device_capabilities.max_packet_size0),
                .attributes = .{ .transfer_type = .Control, .usage = .data },
                .interval = 0,
            });
            self.interface.ep_open(&.{
                .endpoint = .in(.ep0),
                .max_packet_size = .from(device_capabilities.max_packet_size0),
                .attributes = .{ .transfer_type = .Control, .usage = .data },
                .interval = 0,
            });

            // Connect pull-up to signal device ready
            PollRegs.USB_CTRL.modify(.{ .RB_UC_DEV_PU_EN = 1 });

            PollRegs.USB_CTRL.modify(.{
                .RB_UC_CLR_ALL = 0,
            });
        }

        // TODO: replace with fixedbuffer allocator?
        fn endpoint_alloc(self: *Self, size: usize) []align(4) u8 {
            // Checked in every build: past the pool, the endpoint's DMA would write over
            // whatever the linker placed after this device.
            if (self.buffer_pool.len < size) @panic("USBHS buffer_bytes too small for the opened endpoints");
            const out = self.buffer_pool[0..size];
            self.buffer_pool = @alignCast(self.buffer_pool[size..]);
            return out;
        }

        fn st(self: *Self, ep_num: types.Endpoint.Num, dir: types.Dir) *EP_State {
            return &self.endpoints[@backingInt(ep_num)][@backingInt(dir)];
        }

        fn on_bus_reset_local(self: *Self) void {
            self.control = .{};
            self.ep0_owned = false;
            self.ep0_status_retry = false;
            self.discard_ep0_setup = false;
            self.reset_ep0_data();
            // Clear state
            inline for (0..cfg.max_endpoints_count) |i| {
                self.endpoints[i][@backingInt(types.Dir.out)].rx_armed = false;
                self.endpoints[i][@backingInt(types.Dir.out)].rx_last_len = 0;
                self.endpoints[i][@backingInt(types.Dir.in)].tx_busy = false;
            }

            // Default: NAK all non-EP0 endpoints.
            for (1..cfg.max_endpoints_count) |i| {
                const e: u4 = @as(u4, @intCast(i));
                set_rx_ctrl(e, RES_NAK, TOG_DATA0, false);
                set_tx_ctrl(e, RES_NAK, TOG_DATA0, false);
            }

            // EP0 OUT stays closed until a request needs it. The SIE takes SETUP
            // whatever UEP_R_RES says (CH32FV2x_V3x RM v2.5 §22.2.2.10).
            set_tx_ctrl(0, RES_NAK, TOG_DATA0, false);
            set_rx_ctrl(0, RES_NAK, TOG_DATA0, false);
        }

        /// Withdraws both EP0 responses of a request that is no longer current. Its
        /// core state is dropped by the controller's own currentness check.
        fn retire_ep0(self: *Self) void {
            self.control = .{};
            self.ep0_owned = false;
            self.ep0_status_retry = false;
            self.reset_ep0_data();
            self.st(.ep0, .in).tx_busy = false;
            set_tx_ctrl(0, RES_NAK, current_tx_tog(0), false);
            set_rx_ctrl(0, RES_NAK, current_rx_tog(0), false);
        }

        fn current_with(self: *const Self, flags: @TypeOf(PollRegs.USB_INT_FG.read())) bool {
            return self.ep0_owned and flags.RB_UIF_SETUP_ACT == 0 and
                flags.RB_UIF_BUS_RST__RB_UIF_DETECT == 0;
        }

        /// SETUP_ACT and bus reset latch outside the TRANSFER interlock
        /// (CH32FV2x_V3x RM v2.5 §22.2.1.1, §22.2.1.8), so either one ends the
        /// request being served.
        fn ep0_current(itf: *usb.DeviceInterface) bool {
            const self: *Self = @fieldParentPtr("interface", itf);
            return self.current_with(PollRegs.USB_INT_FG.read());
        }

        /// Releases EP0 OUT after a TRANSFER clear. An ACK is republished for the
        /// request still being served, or for a completed control read's status
        /// retry arm; a STALL is restored unless a SETUP replaced it.
        fn resume_ep0_out(self: *Self, rx: @TypeOf(EP_Regs[0].UEP_RX_CTRL.read())) void {
            switch (rx.RES) {
                RES_ACK => {
                    const flags = PollRegs.USB_INT_FG.read();
                    const retry_kept = self.ep0_status_retry and flags.RB_UIF_SETUP_ACT == 0 and
                        flags.RB_UIF_BUS_RST__RB_UIF_DETECT == 0;
                    if (self.current_with(flags) or retry_kept) _ = publish_ep0_out_ack(rx.TOG);
                },
                RES_STALL => if (!nak_ep0_out_if_setup_pending())
                    set_rx_ctrl(0, rx.RES, rx.TOG, rx.AUTO),
                else => {},
            }
        }

        fn reset_ep0_data(self: *Self) void {
            self.ep0_rx_pid = TOG_DATA1;
            self.ep0_listen = null;
            self.ep0_rx_len = null;
        }

        /// Drops a SETUP copy undispatched; the request it superseded is retired.
        /// Both directions are already at NAK.
        fn drop_ep0_setup(self: *Self) void {
            self.control = .{};
            self.ep0_owned = false;
            self.reset_ep0_data();
        }

        // ---- comptime dispatch helpers (required by DeviceController API) ----

        fn call_on_buffer(self: *Self, dir: types.Dir, ep: u4, controller: anytype) void {
            // controller.on_buffer requires comptime ep parameter
            switch (dir) {
                .in => switch (ep) {
                    inline 0...15 => |i| {
                        const num: types.Endpoint.Num = @fromBackingInt(i);
                        controller.on_buffer(&self.interface, .{ .num = num, .dir = .in });
                    },
                },
                .out => switch (ep) {
                    inline 0...15 => |i| {
                        const num: types.Endpoint.Num = @fromBackingInt(i);
                        controller.on_buffer(&self.interface, .{ .num = num, .dir = .out });
                    },
                },
            }
        }

        // ---- Poll loop -------------------------------------------------------

        pub fn poll(self: *Self, in_isr: bool, controller: anytype) void {
            _ = in_isr;
            if (self.detached) |hold| {
                if (hold.expired()) {
                    const core_stale = self.core_stale;
                    self.init();
                    // Before any dispatch of the fresh attachment, as after a bus reset.
                    if (core_stale) controller.on_bus_reset(&self.interface);
                }
                return;
            }

            while (true) {
                const flags = PollRegs.USB_INT_FG.read();
                if (flags.RB_UIF_HST_SOF == 0 and flags.RB_UIF_SUSPEND == 0 and
                    flags.RB_UIF_FIFO_OV == 0 and flags.RB_UIF_BUS_RST__RB_UIF_DETECT == 0 and
                    flags.RB_UIF_SETUP_ACT == 0 and flags.RB_UIF_TRANSFER == 0)
                    break;

                if (flags.RB_UIF_HST_SOF != 0) {
                    // acknowledge SOF but ignore
                    PollRegs.USB_INT_FG.write(.{
                        .RB_UIF_HST_SOF = 1,
                        .RB_UIF_SETUP_ACT = 0,
                    });
                }
                if (flags.RB_UIF_SUSPEND != 0) {
                    // acknowledge SUSPEND but ignore
                    PollRegs.USB_INT_FG.write(.{
                        .RB_UIF_SUSPEND = 1,
                        .RB_UIF_SETUP_ACT = 0,
                    });
                }

                if (flags.RB_UIF_FIFO_OV != 0) {
                    log.warn("FIFO overflow!", .{});
                    // A lost packet cannot be tied to an endpoint (CH32FV2x_V3x RM v2.5
                    // §22.2.1.8): an owned EP0 transfer is retired before any
                    // completion latched with it is handled.
                    if (self.ep0_owned) self.stall_control();
                    PollRegs.USB_INT_FG.write(.{
                        .RB_UIF_FIFO_OV = 1,
                        .RB_UIF_SETUP_ACT = 0,
                    });
                }

                if (flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0) {
                    // Reset and SETUP_ACT can latch independently of the
                    // TRANSFER busy interlock (CH32FV2x_V3x RM v2.5,
                    // §22.2.1.1, §22.2.1.8–9). Retire them before reopening EP0.
                    PollRegs.USB_INT_FG.write(.{
                        .RB_UIF_BUS_RST__RB_UIF_DETECT = 1,
                        .RB_UIF_SETUP_ACT = flags.RB_UIF_SETUP_ACT,
                    });
                    // EP0 OUT is NAK before TRANSFER is released, and no saved arm is
                    // restored: a SETUP the reset clear erased is retried by the host.
                    self.on_bus_reset_local();
                    set_address(&self.interface, 0);
                    if (flags.RB_UIF_TRANSFER != 0) {
                        PollRegs.USB_INT_FG.write(.{
                            .RB_UIF_TRANSFER = 1,
                            .RB_UIF_SETUP_ACT = 0,
                        });
                    }
                    log.debug("bus reset", .{});
                    controller.on_bus_reset(&self.interface);
                    continue;
                }

                if (flags.RB_UIF_SETUP_ACT != 0) {
                    // SETUP makes both directions NAK (CH32FV2x_V3x RM v2.5 §22.2.2.9-10);
                    // repeat it so nothing armed for the old request survives.
                    set_tx_ctrl(0, RES_NAK, current_tx_tog(0), false);
                    set_rx_ctrl(0, RES_NAK, current_rx_tog(0), false);
                    // The settle interval runs from seeing SETUP_ACT.
                    const deadline = settle_deadline();
                    self.ep0_status_retry = false;
                    // SETUP supersedes EP0 transactions. A data endpoint's
                    // completion stays pending for the normal transfer path.
                    // CH32FV2x_V3x RM v2.5, §22.2.1.8–9 (USB_INT_FG/USB_INT_ST).
                    const retire_ep0_transfer = flags.RB_UIF_TRANSFER != 0 and blk: {
                        const status = PollRegs.USB_INT_ST.read();
                        break :blk status.MASK_UIS_H_RES__MASK_UIS_ENDP == 0 and status.MASK_UIS_TOKEN != TOKEN_SOF;
                    };
                    if (self.discard_ep0_setup) {
                        self.discard_ep0_setup = false;
                        self.drop_ep0_setup();
                        PollRegs.USB_INT_FG.write(.{ .RB_UIF_SETUP_ACT = 1 });
                        if (retire_ep0_transfer) {
                            // EP0 OUT is already NAK. Clear only TRANSFER so a
                            // fresh SETUP latched on release remains pending.
                            PollRegs.USB_INT_FG.write(.{ .RB_UIF_TRANSFER = 1, .RB_UIF_SETUP_ACT = 0 });
                        }
                        continue;
                    }
                    // SETUP_ACT latches without TRANSFER holding the SIE busy, so a
                    // replacement can land at any time, and its order against the
                    // SETUP's DMA write is unknown ("USBHS settle rule" in
                    // docs/design/usb-device.md). Clear the latch first, wait the settle
                    // interval, copy twice, then sample again: a SETUP received before
                    // the clear is in the copies, one received after it is latched
                    // again, and copies that differ are a write still landing. Only a
                    // stable copy with no new latch is dispatched.
                    PollRegs.USB_INT_FG.write(.{ .RB_UIF_SETUP_ACT = 1 });
                    var bytes: [8]u8 = undefined;
                    const stable = settle(deadline) and blk: {
                        const buf = self.st(.ep0, .out).buf;
                        sample_ep0(&bytes, buf);
                        break :blk ep0_matches(&bytes, buf);
                    };
                    const after = PollRegs.USB_INT_FG.read();
                    if (!stable or after.RB_UIF_SETUP_ACT != 0 or after.RB_UIF_BUS_RST__RB_UIF_DETECT != 0) {
                        self.drop_ep0_setup();
                        if (retire_ep0_transfer)
                            PollRegs.USB_INT_FG.write(.{ .RB_UIF_TRANSFER = 1, .RB_UIF_SETUP_ACT = 0 });
                        continue;
                    }
                    const setup: types.SetupPacket = @bitCast(bytes);
                    self.setup_data_transfer = .watching;
                    self.handle_setup(&setup, controller);
                    // A revoked lifetime ends the poll with no TRANSFER release or OUT
                    // restore. A detach stopped the SIE, and a reset is consumed first by
                    // the next poll's reset branch.
                    if (!self.interface.live()) {
                        self.setup_data_transfer = .inactive;
                        return;
                    }

                    // Hold TRANSFER through reply publication, including when
                    // the callback retires the endpoint that owns it.
                    const retire_transfer = retire_ep0_transfer or self.setup_data_transfer == .retire;
                    self.setup_data_transfer = .inactive;
                    if (retire_transfer) {
                        const rx = pause_ep0_out();
                        PollRegs.USB_INT_FG.write(.{
                            .RB_UIF_SETUP_ACT = 0,
                            .RB_UIF_TRANSFER = 1,
                        });
                        self.resume_ep0_out(rx);
                    }
                    continue;
                }

                if (flags.RB_UIF_TRANSFER != 0) {
                    const stv = PollRegs.USB_INT_ST.read();
                    const ep: u4 = @as(u4, stv.MASK_UIS_H_RES__MASK_UIS_ENDP);
                    const token: u2 = @as(u2, stv.MASK_UIS_TOKEN);
                    // INT_BUSY holds the transaction and DMA buffer until W1C.
                    self.handle_transfer(ep, token, controller);
                    if (!self.interface.live()) return;
                    if (self.ep0_owned and !ep0_current(&self.interface)) self.retire_ep0();
                    // Keep the old arm off across W1C. Even SETUP arriving
                    // on the release write must be dispatched before OUT.
                    const rx = pause_ep0_out();
                    PollRegs.USB_INT_FG.write(.{
                        .RB_UIF_TRANSFER = 1,
                        .RB_UIF_SETUP_ACT = 0,
                    });
                    self.resume_ep0_out(rx);
                }
            }
        }

        fn handle_setup(self: *Self, setup: *const types.SetupPacket, controller: anytype) void {
            set_tx_ctrl(0, RES_NAK, TOG_DATA1, false);
            set_rx_ctrl(0, RES_NAK, TOG_DATA1, false);
            self.st(.ep0, .in).tx_busy = false;
            self.st(.ep0, .out).rx_last_len = 0;
            self.reset_ep0_data();
            self.control.setup(setup);
            self.ep0_owned = true;
            self.ep0_status_retry = false;
            controller.on_setup_req(&self.interface, setup);
            // A detach or a reset revoked the configuration inside the request: no
            // STALL or EP0 tail ("Exiting a revoked SETUP" in docs/design/usb-device.md).
            if (!self.interface.live()) return;
            if (!ep0_current(&self.interface)) {
                self.retire_ep0();
            } else if (self.control.needs_stall()) self.stall_control();
        }

        fn handle_transfer(self: *Self, ep: u4, token: u2, controller: anytype) void {
            if (ep >= cfg.max_endpoints_count) return;
            switch (token) {
                TOKEN_OUT => self.handle_out(ep, controller),
                TOKEN_SOF => {},
                TOKEN_IN => self.handle_in(ep, controller),
                TOKEN_SETUP => {
                    // SETUP can also be reported through TRANSFER alone.
                    if (ep == 0) {
                        var bytes: [8]u8 = undefined;
                        sample_ep0(&bytes, self.st(.ep0, .out).buf);
                        const setup: types.SetupPacket = @bitCast(bytes);
                        // A SETUP_ACT latched after the copy may have replaced these
                        // bytes; leave the request to that SETUP_ACT's own pass.
                        if (PollRegs.USB_INT_FG.read().RB_UIF_SETUP_ACT != 0) {
                            self.retire_ep0();
                            return;
                        }
                        self.handle_setup(&setup, controller);
                    }
                },
            }
        }

        fn handle_out(self: *Self, ep: u4, controller: anytype) void {
            if (ep == 0 and self.ep0_owned) {
                if (self.ep0_listen) |listen| return self.handle_data0(listen, controller);
            }
            const len: u16 = Regs.USB_RX_LEN.read().R16_USB_RX_LEN;
            const stv = Regs.USB_INT_ST.read();
            const rx_ctrl_reg: *volatile RegCtrl = &EP_Regs[ep].UEP_RX_CTRL;
            const rx_ctrl = rx_ctrl_reg.read();
            log.debug(
                "OUT ep{} len={} tog_ok={} rx_res={} rx_tog={}",
                .{ ep, len, stv.RB_UIS_TOG_OK, rx_ctrl.RES, rx_ctrl.TOG },
            );
            if (ep == 0) {
                // EP0 has no automatic toggle (CH32FV2x_V3x RM §22.2.2.10).
                if (stv.RB_UIS_TOG_OK == 0) return;
                const next = toggle_next(rx_ctrl.TOG);
                if (!self.ep0_owned) {
                    self.ep0_status_retry = false;
                    set_rx_ctrl(0, RES_NAK, next, false);
                    return;
                }
                if (!self.control.out_packet()) {
                    // ACK a control-read status retry, and let TOG_OK filter
                    // the duplicate (USB 2.0 §8.6.4, CH32FV2x_V3x RM
                    // v2.5 §22.2.2.10, UEP_R_RES and UEP_R_TOG). The read is
                    // complete; the retry arm stays, across later TRANSFER releases,
                    // until the next SETUP or reset.
                    const status_out = self.control.direction == .in and self.control.answered;
                    if (status_out) arm_ep0_out(next) else set_rx_ctrl(0, RES_NAK, next, false);
                    if (status_out) {
                        self.ep0_owned = false;
                        self.ep0_status_retry = true;
                    }
                    return;
                }

                // Data with no listen armed for it.
                self.stall_control();
                return;
            }

            const num: types.Endpoint.Num = @fromBackingInt(ep);
            const st_out = self.st(num, .out);

            if (!st_out.rx_armed) return;

            // A follow-up OUT can replace TOG_OK even when INT_BUSY NAKs it.
            // The endpoint toggle advances only on successful reception
            // (CH32FV2x_V3x RM §22.2.1.1, §22.2.1.9 and §22.2.2.10).
            const next = if (rx_ctrl.AUTO) blk: {
                if (rx_ctrl.TOG == st_out.rx_armed_toggle) return;
                break :blk rx_ctrl.TOG;
            } else blk: {
                if (stv.RB_UIS_TOG_OK == 0) return;
                break :blk toggle_next(rx_ctrl.TOG);
            };

            // Disarm before handing over DMA. Preserve the hardware's next PID.
            set_rx_ctrl(ep, RES_NAK, next, rx_ctrl.AUTO);
            st_out.rx_armed = false;

            const n = @min(@as(usize, len), st_out.buf.len);
            st_out.rx_last_len = @as(u16, @intCast(n));

            self.call_on_buffer(.out, ep, controller);
        }

        /// A control write's data packet, served under its held TRANSFER with the
        /// post-copy guard and the settle interval's delayed re-read ("WCH
        /// control-write guard" in docs/design/usb-device.md).
        fn handle_data0(self: *Self, listen: u16, controller: anytype) void {
            const len: u16 = Regs.USB_RX_LEN.read().R16_USB_RX_LEN;
            // A PID that differs from the armed toggle is a retransmission of a packet
            // already delivered (USB 2.0 §8.6.4): the listen stays armed at its PID.
            if (Regs.USB_INT_ST.read().RB_UIS_TOG_OK == 0) return;

            // A replacement or a reset retires the capture; the SETUP_ACT branch or
            // the reset path serves what follows.
            var flags = PollRegs.USB_INT_FG.read();
            if (flags.RB_UIF_SETUP_ACT != 0 or flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0)
                return self.retire_ep0();
            if (flags.RB_UIF_FIFO_OV != 0 or len > listen or len > self.ep0_rx.len)
                return self.stall_control();

            const buf = self.st(.ep0, .out).buf;
            sample_ep0(self.ep0_rx[0..len], buf);
            // The settle interval runs from the end of the copy.
            const deadline = settle_deadline();

            flags = PollRegs.USB_INT_FG.read();
            if (flags.RB_UIF_SETUP_ACT != 0 or flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0)
                return self.retire_ep0();
            if (flags.RB_UIF_FIFO_OV != 0) return self.stall_control();
            // A changed sample with SETUP_ACT clear is a DMA write whose latch has yet
            // to appear.
            if (Regs.USB_RX_LEN.read().R16_USB_RX_LEN != len or !ep0_matches(self.ep0_rx[0..len], buf))
                return self.retire_ep0();
            // A replacement whose DMA write came before its latch shows by now.
            if (!settle(deadline)) return self.retire_ep0();
            flags = PollRegs.USB_INT_FG.read();
            if (flags.RB_UIF_SETUP_ACT != 0 or flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0)
                return self.retire_ep0();
            if (flags.RB_UIF_FIFO_OV != 0) return self.stall_control();

            self.ep0_listen = null;
            self.ep0_rx_pid = toggle_next(self.ep0_rx_pid);
            set_rx_ctrl(0, RES_NAK, self.ep0_rx_pid, false);
            self.ep0_rx_len = len;
            _ = self.control.out_packet();
            self.call_on_buffer(.out, 0, controller);
            self.ep0_rx_len = null;
            if (!self.interface.live()) return;
            if (!ep0_current(&self.interface))
                self.retire_ep0()
            else if (self.control.needs_stall())
                self.stall_control();
        }

        // IN => into host from device
        fn handle_in(self: *Self, ep: u4, controller: anytype) void {
            const num: types.Endpoint.Num = @fromBackingInt(ep);
            const st_in = self.st(num, .in);

            if (!st_in.tx_busy) {
                // EP0 is never left at ACK without `tx_busy`; keep a STALL set since.
                if (ep != 0) set_tx_ctrl(ep, RES_NAK, current_tx_tog(ep), false);
                return;
            }

            // Mark free before calling on_buffer(), so EP0_IN logic can immediately queue next chunk.
            st_in.tx_busy = false;
            const next = toggle_next(current_tx_tog(ep));
            set_tx_ctrl(ep, RES_NAK, next, false);

            if (ep == 0) {
                if (!self.ep0_owned) return;
                if (self.control.direction == .out) {
                    // Status IN of a no-data request or control write. Only the
                    // pending address is committed; EP0 OUT stays closed.
                    if (ep0_current(&self.interface) and @hasDecl(@TypeOf(controller.*), "on_ep0_status_in"))
                        controller.on_ep0_status_in(&self.interface);
                    self.ep0_owned = false;
                    return;
                }
            }

            // Notify controller/drivers of IN completion.
            self.call_on_buffer(.in, ep, controller);
        }

        // ---- VTable functions ------------------------------------------------

        fn set_address(_: *usb.DeviceInterface, addr: u7) void {
            log.info("set_address {}", .{addr});
            PollRegs.USB_DEV_AD.modify(.{ .MASK_USB_ADDR = addr });
        }

        fn stall_control(self: *Self) void {
            // USB 2.0, 9.2.7 / 8.5.3.4; CH32FV2x_V3x RM v2.2,
            // 22.2.2.9-10, UEP_T_RES / UEP_R_RES.
            self.control = .{};
            self.ep0_owned = false;
            self.ep0_status_retry = false;
            self.reset_ep0_data();
            self.st(.ep0, .in).tx_busy = false;
            set_tx_ctrl(0, RES_STALL, current_tx_tog(0), false);
            set_rx_ctrl(0, RES_STALL, current_rx_tog(0), false);
        }

        fn retire_setup_data_transfer(self: *Self, endpoint: ?types.Endpoint) void {
            const held = self.held_data_transfer() orelse return;
            if (endpoint) |e| {
                if (held.num != e.num or held.dir != e.dir) return;
            }
            self.setup_data_transfer = .retire;
        }

        /// The data endpoint whose transaction the TRANSFER held through SETUP dispatch
        /// reports, read from INT_FG and INT_ST (CH32FV2x_V3x RM v2.5 §§22.2.1.8–9). Null
        /// outside a SETUP_ACT dispatch, with no TRANSFER latched, or when INT_ST names EP0
        /// or a token other than IN or OUT.
        fn held_data_transfer(self: *const Self) ?types.Endpoint {
            if (self.setup_data_transfer != .watching or PollRegs.USB_INT_FG.read().RB_UIF_TRANSFER == 0) return null;
            const status = PollRegs.USB_INT_ST.read();
            const ep = status.MASK_UIS_H_RES__MASK_UIS_ENDP;
            if (ep == 0) return null;
            const dir: types.Dir = switch (status.MASK_UIS_TOKEN) {
                TOKEN_OUT => .out,
                TOKEN_IN => .in,
                else => return null,
            };
            return .{ .num = @fromBackingInt(ep), .dir = dir };
        }

        fn ep_close_all(itf: *usb.DeviceInterface) void {
            const self: *Self = @fieldParentPtr("interface", itf);
            for (1..cfg.max_endpoints_count) |i| {
                const ep: u4 = @intCast(i);
                set_tx_ctrl(ep, RES_NAK, TOG_DATA0, false);
                set_rx_ctrl(ep, RES_NAK, TOG_DATA0, false);
                self.st(@fromBackingInt(ep), .in).tx_busy = false;
                self.st(@fromBackingInt(ep), .out).rx_armed = false;
                self.st(@fromBackingInt(ep), .out).rx_last_len = 0;
            }
            // CH32FV2x_V3x RM v2.2, 22.2.2.1, UEP_CONFIG: EP0 remains
            // available for the next SETUP; all data endpoint directions are disabled.
            PollRegs.UEP_CONFIG__UHOST_CTRL.write_raw(0);
            PollRegs.UEP_TYPE.write_raw(0);
            self.retire_setup_data_transfer(null);
        }

        fn ep_open(itf: *usb.DeviceInterface, desc_ptr: *const descriptor.Endpoint) void {
            const self: *Self = @fieldParentPtr("interface", itf);
            const desc = desc_ptr.*;

            const e = desc.endpoint;
            const ep_i: u4 = epn(e.num);
            assert(ep_i < cfg.max_endpoints_count);
            log.info("ep_open called for ep{}", .{ep_i});

            const mps: u16 = desc.max_packet_size.native();
            assert(mps > 0 and mps <= 2047);

            // Reopening EP0 would withdraw the reply of the request being served.
            if (e.num == .ep0 and self.ep0_owned) return;

            // EP0 shares a single DMA buffer for both directions.
            if (e.num == .ep0) {
                const out_st = self.st(.ep0, .out);
                const in_st = self.st(.ep0, .in);
                const dma: *volatile Reg_U32 = EP0_DMA;
                if (dma.raw == 0) {
                    log.warn("EP0 DMA is null!", .{});
                }
                if (out_st.buf.len == 0 and in_st.buf.len == 0) {
                    // this should probably be fixed at 64 bytes for EP0 for HS?
                    const buf = self.endpoint_alloc(64);
                    out_st.buf = buf;
                    in_st.buf = buf;

                    const ptr_val: u32 = @truncate(@intFromPtr(buf.ptr));
                    log.debug("Setting EP0 DMA buffer at {x}, len={}", .{ ptr_val, buf.len });
                    dma.raw = ptr_val;
                    UEP_MAX_LEN[0].limit.raw = 64;
                } else {
                    // Ensure both directions point at the same backing buffer.
                    if (out_st.buf.len == 0) out_st.buf = in_st.buf;
                    if (in_st.buf.len == 0) in_st.buf = out_st.buf;
                }
            } else {
                log.debug("ep_open ep{} dir={}", .{ ep_i, e.dir });
                // Non-EP0: separate DMA buffers per direction
                const st_ep = self.st(e.num, e.dir);

                if (st_ep.buf.len == 0) {
                    st_ep.buf = self.endpoint_alloc(@as(usize, 512));
                }

                const ptr_val: u32 = @truncate(@intFromPtr(st_ep.buf.ptr));

                // The host can configure again without a bus reset (SET_CONFIGURATION), so an
                // endpoint may be opened while a packet from its previous configuration is still
                // armed. Withdraw the packet and retire any latched completion before reuse.
                switch (e.dir) {
                    .out => set_rx_ctrl(ep_i, RES_NAK, TOG_DATA0, switch (desc.attributes.transfer_type) {
                        .Bulk, .Interrupt => true,
                        .Control, .Isochronous => false,
                    }),
                    .in => set_tx_ctrl(ep_i, RES_NAK, TOG_DATA0, false),
                }
                self.retire_setup_data_transfer(e);
                if (e.dir == .out) {
                    const rx_dma: *volatile Reg_U32 = &UEP_RX_DMA[ep_i - 1];
                    rx_dma.raw = ptr_val;
                    UEP_MAX_LEN[ep_i].limit.raw = mps;
                    st_ep.rx_armed = false;
                    st_ep.rx_last_len = 0;
                } else {
                    const tx_dma: *volatile Reg_U32 = &UEP_TX_DMA[ep_i - 1];
                    tx_dma.raw = ptr_val;
                    st_ep.tx_busy = false;
                }
            }
            log.debug("allocation and DMA setup done for ep{}", .{ep_i});

            const tx_len: *volatile Reg_U16 = &EP_Regs[ep_i].UEP_T_LEN;
            tx_len.raw = 0;

            // Enable endpoint direction in UEP_CONFIG bitmaps.
            // TODO: make this a function, too ugly here
            var cfg_raw: u32 = PollRegs.UEP_CONFIG__UHOST_CTRL.raw;
            if (e.num != .ep0) {
                if (e.dir == .in) cfg_raw |= (@as(u32, 1) << ep_i) else cfg_raw |= (@as(u32, 1) << (16 + @as(u5, ep_i)));
            }
            PollRegs.UEP_CONFIG__UHOST_CTRL.raw = cfg_raw;

            // Endpoint type ISO marking (only for ISO endpoints).
            if (e.num != .ep0 and desc.attributes.transfer_type == .Isochronous) {
                var type_raw: u32 = PollRegs.UEP_TYPE.raw;
                if (e.dir == .in) type_raw |= (@as(u32, 1) << ep_i) else type_raw |= (@as(u32, 1) << (16 + @as(u5, ep_i)));
                PollRegs.UEP_TYPE.raw = type_raw;
            }

            // EP0 stays NAK until a SETUP makes a request own it.
            if (e.num == .ep0) switch (e.dir) {
                .out => set_rx_ctrl(0, RES_NAK, TOG_DATA0, false),
                .in => set_tx_ctrl(0, RES_NAK, TOG_DATA0, false),
            };

            log.debug("ep_open completed for ep{}", .{ep_i});
        }

        fn ep_listen(itf: *usb.DeviceInterface, ep_num: types.Endpoint.Num, len: types.PacketLength) void {
            log.info("ep_listen called for ep{} len={}", .{ ep_num, len });
            const self: *Self = @fieldParentPtr("interface", itf);

            // EP0 data OUT is armed only when the current request asks for it, at the
            // packet's expected PID.
            if (ep_num == .ep0) {
                if (!ep0_current(itf)) return;
                self.control.listen();
                if (!self.control.out_data) return;
                self.ep0_listen = @intCast(@min(@as(usize, len), self.ep0_rx.len));
                arm_ep0_out(self.ep0_rx_pid);
                return;
            }

            const ep_i: u4 = epn(ep_num);
            if (ep_i >= cfg.max_endpoints_count)
                @panic("ep_listen called for invalid endpoint");

            const st_out = self.st(ep_num, .out);
            if (st_out.buf.len == 0)
                @panic("ep_listen called for endpoint with no buffer allocated");

            // Must not be called again until packet received.
            if (st_out.rx_armed)
                @panic("ep_listen called while OUT endpoint already armed");

            self.arm_out(ep_num, len);
        }

        /// Arms one listen of `len` on an unarmed data OUT endpoint at its current R_TOG,
        /// dropping the length of a packet reported and not read.
        fn arm_out(self: *Self, ep_num: types.Endpoint.Num, len: types.PacketLength) void {
            const ep_i: u4 = epn(ep_num);
            const st_out = self.st(ep_num, .out);
            const limit = @min(st_out.buf.len, @as(usize, @intCast(len)));
            const rx_ctrl = EP_Regs[ep_i].UEP_RX_CTRL.read();
            st_out.rx_limit = @as(u16, @intCast(limit));
            st_out.rx_armed_toggle = rx_ctrl.TOG;
            st_out.rx_armed = true;
            st_out.rx_last_len = 0;

            UEP_MAX_LEN[ep_i].limit.raw = st_out.rx_limit;

            asm volatile ("");
            set_rx_ctrl(ep_i, RES_ACK, rx_ctrl.TOG, rx_ctrl.AUTO);
        }

        fn ep_readv(itf: *usb.DeviceInterface, ep_num: types.Endpoint.Num, data: []const []u8) types.PacketLength {
            const self: *Self = @fieldParentPtr("interface", itf);

            var remaining: []const u8 = if (ep_num == .ep0) blk: {
                // The guarded copy, once (`handle_data0`).
                const len = self.ep0_rx_len orelse return 0;
                self.ep0_rx_len = null;
                break :blk self.ep0_rx[0..len];
            } else blk: {
                const st_out = self.st(ep_num, .out);
                assert(st_out.buf.len != 0);
                const want: usize = @as(usize, st_out.rx_last_len);
                assert(want <= st_out.buf.len);
                // Must be called exactly once per received packet.
                st_out.rx_last_len = 0;
                break :blk st_out.buf[0..want];
            };
            var copied: usize = 0;

            for (data) |dst| {
                if (remaining.len == 0) break;
                const n = @min(dst.len, remaining.len);
                @memcpy(dst[0..n], remaining[0..n]);
                remaining = remaining[n..];
                copied += n;
            }

            // Driver is responsible for re-arming via ep_listen().
            return @intCast(copied);
        }

        fn ep_writev(itf: *usb.DeviceInterface, ep_num: types.Endpoint.Num, vec: []const []const u8) types.PacketLength {
            const self: *Self = @fieldParentPtr("interface", itf);
            assert(vec.len > 0);

            const ep_i: u4 = epn(ep_num);
            assert(ep_i < cfg.max_endpoints_count);

            const st_in = self.st(ep_num, .in);
            assert(st_in.buf.len != 0);

            if (ep_num != .ep0) {
                // Nothing is armed for a revoked configuration. A reset already latched
                // revokes it here, and the next poll's reset branch retires it.
                if (!itf.live()) return 0;
                if (PollRegs.USB_INT_FG.read().RB_UIF_BUS_RST__RB_UIF_DETECT != 0) {
                    itf.revoke(.unavailable);
                    return 0;
                }
            }

            if (st_in.tx_busy) {
                log.warn("ep_writev called while {} IN endpoint busy, returning 0", .{ep_num});
                // The class submits only to an idle endpoint (`usb.DeviceInterface.ep_open`).
                if (ep_num != .ep0 and itf.opened.contains(.in(ep_num))) self.submission_fault();
                return 0;
            }

            if (ep_num == .ep0) {
                // A stale or replaced request publishes nothing. A pending SETUP and
                // its latch are kept intact for the next poll.
                const flags = PollRegs.USB_INT_FG.read();
                if (!self.current_with(flags)) {
                    if (flags.RB_UIF_SETUP_ACT != 0) set_rx_ctrl(0, RES_NAK, current_rx_tog(0), false);
                    return 0;
                }
                self.control.reply();
            }

            // Copy vector into DMA buffer (up to MPS/buffer size)
            var w: usize = 0;
            for (vec) |chunk| {
                if (w >= st_in.buf.len) break;
                const n = @min(chunk.len, st_in.buf.len - w);
                @memcpy(st_in.buf[w .. w + n], chunk[0..n]);
                w += n;
            }

            if (ep_num == .ep0) {
                // USBHS uses one EP0 DMA address for both directions
                // (CH32FV2x_V3x RM v2.5, §22.2.2). SETUP_ACT can latch
                // independently of the TRANSFER interlock (§22.2.1.1, §22.2.1.8).
                // A SETUP accepted during this copy may no longer
                // contain a valid request. Drop the reply and let the host retry.
                // A new SETUP can still latch between this final check and
                // the TX arm because the register operations are separate.
                if (nak_ep0_out_if_setup_pending()) {
                    if (w != 0) self.discard_ep0_setup = true;
                    set_tx_ctrl(0, RES_NAK, TOG_DATA0, false);
                    return 0;
                }
                // A control read's status OUT is DATA1 (USB 2.0 §8.5.3).
                // The recheck can see a SETUP that latched after the copy.
                if (self.control.direction == .in and !publish_ep0_out_ack(TOG_DATA1)) {
                    if (w != 0) self.discard_ep0_setup = true;
                    return 0;
                }
            }

            const tx_len: *volatile Reg_U16 = &EP_Regs[ep_i].UEP_T_LEN;
            tx_len.raw = @as(u16, @intCast(w));

            st_in.tx_busy = true;
            // Arm IN

            if (ep_num == .ep0 and self.control.direction == .out) {
                // The status IN of a control write or a no-data request is DATA1 (USB
                // 2.0 §8.5.3), whatever the register holds.
                set_tx_ctrl(0, RES_ACK, TOG_DATA1, false);
            } else set_tx_ctrl(ep_i, RES_ACK, current_tx_tog(ep_i), false);

            if (ep_num == .ep0) {
                // A SETUP or reset that latched after the last check overtakes the
                // reply and retires the request. A SETUP that reply bytes may have
                // been copied over is dropped, and the host retries it; a zero-length
                // status copies nothing, so its SETUP is dispatched.
                const flags = PollRegs.USB_INT_FG.read();
                if (flags.RB_UIF_SETUP_ACT != 0 or flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0) {
                    self.retire_ep0();
                    if (w != 0 and flags.RB_UIF_SETUP_ACT != 0) self.discard_ep0_setup = true;
                    return 0;
                }
            }

            // For ZLP ACK, usb.DeviceInterface.ep_ack() expects ep_writev() returns 0.
            return @intCast(w);
        }

        /// An open idle data IN endpoint refused a whole packet: a HAL fault, which stops the
        /// function before the refusal reaches the class (docs/design/usb-device.md, "CDC ACM
        /// terminal sessions", IN acceptance). Reached only while the interface is live, when
        /// the function is running.
        fn submission_fault(self: *Self) void {
            self.stop();
            self.core_stale = true;
            self.interface.revoke(.detached);
        }

        /// Retires a CDC session's bulk endpoint ("WCH retirement without a fence" in
        /// docs/design/usb-device.md). Without `cfg.retire_in_place` it stops the whole
        /// function at the first call. With it, an IN with output in flight stops the
        /// function, since nothing withdraws an armed packet, and so does an OUT whose
        /// toggle has moved without a held TRANSFER that INT_FG and INT_ST attribute to it
        /// (the tripwire). Every other call writes only an endpoint at NAK, or one under
        /// that held TRANSFER, and returns success. A bus reset latched at entry, or after
        /// the OUT call's write, returns `Unavailable` with nothing more written.
        fn ep_retire(itf: *usb.DeviceInterface, ep: types.Endpoint, replacement: ?types.PacketLength) usb.DeviceInterface.RetireError!void {
            const self: *Self = @fieldParentPtr("interface", itf);
            if (self.detached != null) return error.Detached;
            if (!cfg.retire_in_place) {
                self.stop();
                return error.Detached;
            }
            if (bus_reset_latched()) return error.Unavailable;
            switch (ep.dir) {
                // `tx_busy` is set from the arm until the completion is served: the
                // packet is armed, or taken with its TRANSFER still latched.
                .in => if (self.st(ep.num, .in).tx_busy) {
                    self.stop();
                    return error.Detached;
                },
                .out => {
                    const st_out = self.st(ep.num, .out);
                    if (!st_out.rx_armed) {
                        // A reported packet at the NAK `handle_out` wrote: drop it and
                        // listen again.
                        self.arm_out(ep.num, replacement.?);
                    } else {
                        const ep_i: u4 = epn(ep.num);
                        const rx_ctrl = EP_Regs[ep_i].UEP_RX_CTRL.read();
                        // A data endpoint toggles automatically (`ep_open`), so the listen
                        // has accepted nothing while R_TOG is still its armed toggle.
                        assert(rx_ctrl.AUTO);
                        if (rx_ctrl.TOG == st_out.rx_armed_toggle) return;
                        // An accepted packet. Scrub it only under its own held TRANSFER,
                        // which busy-NAKs the endpoint (RM v2.5 §22.2.1.1); otherwise an
                        // RX_CTRL write could race a live ACK.
                        const held = self.held_data_transfer();
                        if (held == null or held.?.num != ep.num or held.?.dir != .out) {
                            self.stop();
                            return error.Detached;
                        }
                        set_rx_ctrl(ep_i, RES_ACK, rx_ctrl.TOG, true);
                        st_out.rx_armed_toggle = rx_ctrl.TOG;
                        // The dispatch's tail releases the TRANSFER undelivered.
                        self.setup_data_transfer = .retire;
                    }
                    if (bus_reset_latched()) return error.Unavailable;
                },
            }
        }

        fn bus_reset_latched() bool {
            return PollRegs.USB_INT_FG.read().RB_UIF_BUS_RST__RB_UIF_DETECT != 0;
        }

        /// Resets the SIE and clears the FIFO and flags as `usbhs_hw_init` does, then
        /// releases both with DMA off and the pull-up removed, and masks and clears every
        /// interrupt (CH32FV2x_V3x RM v2.5 §§22.2.1.1, 22.2.1.2, 22.2.1.8). No endpoint
        /// register or DMA buffer is touched; `init` rebuilds them.
        ///
        /// The SIE is not held in reset through the hold: PB6/PB7 switch to USBIO mode
        /// only once RST_SIE is cleared (RM V2.2 §22.2.1.1), and at full speed a held
        /// reset keeps the bus in J, so the host never sees the disconnect. This is WCH's
        /// own disable (EVT SimulateCDC `USBHS_Device_Init(DISABLE)`: RST_SIE | CLR_ALL,
        /// 10 µs, then zero). With DMA off the SIE writes no buffer during the hold.
        fn stop(self: *Self) void {
            PollRegs.USB_CTRL.write(.{ .RB_UC_RST_SIE = 1, .RB_UC_CLR_ALL = 1 });
            wait_sie_reset();
            PollRegs.USB_CTRL.raw = 0;
            PollRegs.USB_INT_EN.write(.{});
            clear_all_flags();
            self.ep0_owned = false;
            self.ep0_status_retry = false;
            self.core_stale = false;
            self.detached = .begin(usb_detach.min_hold_us);
        }

        fn clear_all_flags() void {
            PollRegs.USB_INT_FG.write(.{
                .RB_UIF_BUS_RST__RB_UIF_DETECT = 1,
                .RB_UIF_TRANSFER = 1,
                .RB_UIF_SUSPEND = 1,
                .RB_UIF_HST_SOF = 1,
                .RB_UIF_FIFO_OV = 1,
                .RB_UIF_SETUP_ACT = 1,
            });
        }

        // ---- HW init ---------------------------------------------------------

        /// How long RST_SIE is held: 10 µs at 144 MHz, as WCH's EVT `Delay_Us(10)`.
        fn wait_sie_reset() void {
            // TODO: replace with timer delay
            var i: u32 = 0;
            while (i < 1440) : (i += 1) {
                asm volatile ("nop");
            }
        }

        fn usbhs_hw_init() void {
            log.info("USBHS hw_init starting", .{});

            // Reset SIE and clear FIFO
            PollRegs.UHOST_CTRL.raw = 0;
            PollRegs.UHOST_CTRL.modify(.{ .RB_UH_PHY_SUSPENDM = 1 });
            PollRegs.USB_CTRL.raw = 0; // not sure if writing zero then val is ok?
            PollRegs.USB_CTRL.modify(.{
                .RB_UC_CLR_ALL = 1,
                .RB_UC_RST_SIE = 1,
                .RB_UC_INT_BUSY = 1,
            });
            wait_sie_reset();

            PollRegs.USB_CTRL.modify(.{
                .RB_UC_RST_SIE = 0,
            });

            PollRegs.USB_CTRL.modify(.{
                .RB_UC_DMA_EN = 1,
                .RB_UC_INT_BUSY = 1,
                .RB_UC_SPEED_TYPE = speed_type(cfg),
            });

            // Enable source interrupts (we poll these flags, interrupt disabled)
            PollRegs.USB_INT_EN.modify(.{
                .RB_U_1WIRE_MODE = 1, // actually SETUP_ACT?
                .RB_UIE_BUS_RST__RB_UIE_DETECT = 1,
                .RB_UIE_TRANSFER = 1,
                .RB_UIE_SUSPEND = 1,
                .RB_UIE_FIFO_OV = 1,
                // .RB_UIE_HST_SOF = 1,
            });
            // CLR_ALL is still held; a flag latched before the stop is consumed
            // explicitly as well, before the pull-up and dispatch (RM v2.5 §22.2.1.8).
            clear_all_flags();
        }
    };
}

///! Skeleton ISR
pub fn usbhs_interrupt_handler() callconv(microzig.cpu.riscv_calling_convention) void {
    Regs.USB_INT_FG.write(Regs.USB_INT_FG.read());
    @panic("Don't Enable USBHS Interrupt, Not yet supported!");
}

test "USBHS bus reset discards pending SETUP" {
    const Device = Polled(.{}, .{});
    const Controller = struct {
        resets: usize = 0,
        setups: usize = 0,
        setup_during_reset: bool = false,
        second_reset: bool = false,

        pub fn on_bus_reset(self: *@This(), _: *usb.DeviceInterface) void {
            self.resets += 1;
            if (self.setup_during_reset) {
                self.setup_during_reset = false;
                test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
            }
            if (self.second_reset) {
                self.second_reset = false;
                test_poll_regs.USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
            }
        }

        pub fn on_setup_req(self: *@This(), _: *usb.DeviceInterface, _: *const types.SetupPacket) void {
            self.setups += 1;
        }

        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: types.Endpoint) void {
            unreachable;
        }
    };
    var dev: Device = undefined;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.detached = null;
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.control = .{};
    dev.ep0_owned = false;
    dev.discard_ep0_setup = false;
    dev.ep0_status_retry = false;
    var setup: [8]u8 align(4) = .{ 0, 9, 1, 0, 0, 0, 0, 0 }; // SET_CONFIGURATION(1)
    dev.st(.ep0, .out).buf = &setup;
    var ctl: Controller = .{};
    test_poll_regs.USB_INT_ST.write(.{ .MASK_UIS_TOKEN = TOKEN_SETUP });

    for ([_]TestFlags{
        .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1, .RB_UIF_SETUP_ACT = 0, .RB_UIF_TRANSFER = 1 },
        .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1, .RB_UIF_SETUP_ACT = 1 },
        .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1, .RB_UIF_SETUP_ACT = 1, .RB_UIF_TRANSFER = 1 },
    }, 1..) |pending, resets| {
        set_tx_ctrl(0, RES_ACK, TOG_DATA1, false);
        test_poll_regs.USB_INT_FG.pending = pending;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(resets, ctl.resets);
        try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
        try std.testing.expectEqual(0, ctl.setups);
        try std.testing.expectEqual(TestFlags{ .RB_UIF_SETUP_ACT = 0 }, test_poll_regs.USB_INT_FG.pending);
    }

    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 1 };
    dev.poll(false, &ctl);
    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 0, .RB_UIF_TRANSFER = 1 };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.setups);
    // A flag outside the reset snapshot remains pending.
    ctl.setup_during_reset = true;
    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1, .RB_UIF_SETUP_ACT = 0 };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(3, ctl.setups);

    // A SETUP that arrived before a second reset must be discarded.
    const resets = ctl.resets;
    const setups = ctl.setups;
    ctl.setup_during_reset = true;
    ctl.second_reset = true;
    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1, .RB_UIF_SETUP_ACT = 0 };
    dev.poll(false, &ctl);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(resets + 2, ctl.resets);
    try std.testing.expectEqual(setups, ctl.setups);
}

test "USBHS bulk packet size follows the selected speed" {
    try std.testing.expectEqual(64, Polled(.{}, .{ .prefer_high_speed = false }).device_capabilities.max_packet_size);
    try std.testing.expectEqual(512, Polled(.{}, .{ .prefer_high_speed = true }).device_capabilities.max_packet_size);
}

fn expect_setup_during_callback(comptime reset: bool, comptime reply: enum { none, pending_setup, racing_setup, racing_out_ack, racing_status_in }) !void {
    const Device = Polled(.{}, .{});
    const get_descriptor = [8]u8{ 0x80, 6, 0, 1, 0, 0, 18, 0 };
    const set_address_request = [8]u8{ 0, 5, 2, 0, 0, 0, 0, 0 };
    const set_line_coding = [8]u8{ 0x21, 0x20, 0, 0, 0, 0, 7, 0 };
    const racing = reply == .racing_setup or reply == .racing_out_ack or reply == .racing_status_in;
    const dropped = reply == .racing_setup or reply == .racing_out_ack;
    const original = if (reply == .racing_status_in) [8]u8{ 0, 9, 0, 0, 0, 0, 0, 0 } else get_descriptor;
    const replacement = if (racing) set_line_coding else set_address_request;
    const Controller = struct {
        requests: [3][8]u8 = undefined,
        count: usize = 0,
        collision_rx_response: ?u2 = null,

        pub fn on_bus_reset(_: *@This(), itf: *usb.DeviceInterface) void {
            latch_setup(itf);
        }

        pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, packet: *const types.SetupPacket) void {
            const raw: [8]u8 = @bitCast(packet.*);
            if (std.mem.eql(u8, &raw, &original)) {
                if (racing) {
                    const dev: *Device = @fieldParentPtr("interface", itf);
                    dev.st(.ep0, .out).buf[0..8].* = replacement;
                    // Surface the event on the post-copy read, or on the recheck
                    // after the status OUT arm is published.
                    test_poll_regs.USB_INT_FG.reads_until_setup = if (reply == .racing_out_ack) 3 else 2;
                } else {
                    latch_setup(itf);
                }
                if (reply != .none) {
                    const dev: *Device = @fieldParentPtr("interface", itf);
                    const payload = if (reply == .racing_status_in) "" else "\x12\x01\x00\x02\x00\x00\x00\x40";
                    const written = Device.ep_writev(itf, .ep0, &.{payload});
                    assert(written == 0);
                    assert(test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT == 1);
                    assert(!dev.st(.ep0, .in).tx_busy);
                    self.collision_rx_response = EP_Regs[0].UEP_RX_CTRL.read().RES;
                }
            }
            if (racing and std.mem.eql(u8, &raw, &replacement)) {
                assert(EP_Regs[0].UEP_RX_CTRL.read().RES == RES_NAK);
                Device.ep_listen(itf, .ep0, 7);
            }
            self.requests[self.count] = @bitCast(packet.*);
            self.count += 1;
        }

        fn latch_setup(itf: *usb.DeviceInterface) void {
            const dev: *Device = @fieldParentPtr("interface", itf);
            dev.st(.ep0, .out).buf[0..8].* = replacement;
            test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
        }

        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: types.Endpoint) void {
            unreachable;
        }
    };
    var dev: Device = undefined;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.detached = null;
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.control = .{};
    dev.ep0_owned = false;
    dev.discard_ep0_setup = false;
    dev.ep0_status_retry = false;
    var dma: [64]u8 align(4) = undefined;
    dma[0..8].* = original;
    dev.st(.ep0, .out).buf = &dma;
    dev.st(.ep0, .in).buf = &dma;

    var ctl: Controller = .{};
    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = @intFromBool(reset), .RB_UIF_SETUP_ACT = 1 };
    dev.poll(false, &ctl);
    const expected: []const [8]u8 = if (reset) &.{replacement} else if (dropped) &.{original} else &.{ original, replacement };
    try std.testing.expectEqualSlices([8]u8, expected, ctl.requests[0..ctl.count]);
    if (racing) {
        try std.testing.expectEqual(@as(?u2, RES_NAK), ctl.collision_rx_response);
        try std.testing.expectEqual(0, test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT);
        try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
        try std.testing.expect(!dev.st(.ep0, .in).tx_busy);
    }
    if (dropped) {
        try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);

        Controller.latch_setup(&dev.interface);
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{ original, replacement }, ctl.requests[0..ctl.count]);
    }
    if (racing) {
        const rx = EP_Regs[0].UEP_RX_CTRL.read();
        try std.testing.expectEqual(RES_ACK, rx.RES);
        try std.testing.expectEqual(TOG_DATA1, rx.TOG);
    }
}

test "USBHS preserves a SETUP accepted during a reset callback" {
    try expect_setup_during_callback(true, .none);
}

test "USBHS preserves a SETUP accepted during a SETUP callback" {
    try expect_setup_during_callback(false, .none);
}

test "USBHS preserves a pending SETUP when the previous reply starts" {
    try expect_setup_during_callback(false, .pending_setup);
}

test "USBHS drops SETUP bytes overwritten by a control reply and accepts the retry" {
    try expect_setup_during_callback(false, .racing_setup);
}

test "USBHS drops SETUP bytes overwritten by a control reply when SETUP races the status OUT arm" {
    try expect_setup_during_callback(false, .racing_out_ack);
}

test "USBHS leaves a control write unarmed when it replaces a status IN" {
    try expect_setup_during_callback(false, .racing_status_in);
}

fn expect_ep0_replacement(comptime arm: enum { read, listen }, comptime timing: enum { pending, publishing, releasing }) !void {
    const Device = Polled(.{}, .{});
    const old_write = [8]u8{ 0x21, 0x20, 0, 0, 0, 0, 7, 0 };
    const replacement = [8]u8{ 0x21, 0x20, 0, 0, 1, 0, 7, 0 };
    const Controller = struct {
        rx_response: ?u2 = null,
        replacements: usize = 0,
        written: ?types.PacketLength = null,

        fn stage_replacement(itf: *usb.DeviceInterface, reads: u2) void {
            const dev: *Device = @fieldParentPtr("interface", itf);
            const dma = dev.st(.ep0, .out).buf[0..8];
            if (reads == 0) {
                dma.* = replacement;
                test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
            } else {
                test_poll_regs.USB_INT_FG.setup_on_read = .{ .dma = dma, .bytes = replacement };
                test_poll_regs.USB_INT_FG.reads_until_setup = reads;
            }
        }

        pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            if (ep.num != .ep0 or ep.dir != .in) unreachable;
            assert(EP_Regs[0].UEP_RX_CTRL.read().RES == RES_ACK);
            if (timing != .releasing) stage_replacement(itf, if (timing == .pending) 0 else 3);
            self.written = Device.ep_writev(itf, .ep0, &.{"chunk"});
            if (timing == .releasing) stage_replacement(itf, 1);
            self.rx_response = EP_Regs[0].UEP_RX_CTRL.read().RES;
        }

        pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, packet: *const types.SetupPacket) void {
            const raw: [8]u8 = @bitCast(packet.*);
            if (std.mem.eql(u8, &raw, &old_write)) {
                stage_replacement(itf, if (timing == .pending) 0 else 2);
                Device.ep_listen(itf, .ep0, 7);
                self.rx_response = EP_Regs[0].UEP_RX_CTRL.read().RES;
            } else {
                assert(std.mem.eql(u8, &raw, &replacement));
                self.replacements += 1;
                Device.ep_listen(itf, .ep0, 7);
            }
        }

        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {
            unreachable;
        }
    };
    var dev: Device = undefined;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.detached = null;
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.discard_ep0_setup = false;
    dev.ep0_status_retry = false;
    dev.control = .{ .direction = .in, .answered = true };
    dev.ep0_owned = true;
    var dma: [64]u8 align(4) = undefined;
    dma[0..8].* = old_write;
    dev.st(.ep0, .out).buf = &dma;
    dev.st(.ep0, .in).buf = &dma;
    var ctl: Controller = .{};
    test_poll_regs.USB_INT_FG.rx_response_at_transfer_release = null;
    if (arm == .read) {
        dev.st(.ep0, .in).tx_busy = true;
        set_rx_ctrl(0, RES_ACK, TOG_DATA1, false);
        set_tx_ctrl(0, RES_ACK, TOG_DATA1, false);
        test_poll_regs.USB_INT_ST.write(.{ .MASK_UIS_TOKEN = TOKEN_IN });
        test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 0, .RB_UIF_TRANSFER = 1 };
    } else {
        test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 1 };
    }
    dev.poll(false, &ctl);

    if (arm == .read) {
        try std.testing.expectEqual(@as(?types.PacketLength, if (timing == .releasing) 5 else 0), ctl.written);
        try std.testing.expectEqual(@as(?u2, RES_NAK), test_poll_regs.USB_INT_FG.rx_response_at_transfer_release);
    }
    try std.testing.expectEqual(@as(?u2, if (timing == .releasing) RES_ACK else RES_NAK), ctl.rx_response);
    if (arm == .read and timing == .publishing) {
        // The reply was copied over the shared buffer before the SETUP was seen, so
        // its bytes are dropped; the host's retry is dispatched.
        try std.testing.expectEqual(0, ctl.replacements);
        Controller.stage_replacement(&dev.interface, 0);
        dev.poll(false, &ctl);
    }
    try std.testing.expectEqual(1, ctl.replacements);
    const rx = EP_Regs[0].UEP_RX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, rx.RES);
    try std.testing.expectEqual(TOG_DATA1, rx.TOG);
}

test "USBHS mutes an armed control read when SETUP is pending or races the ACK write" {
    try expect_ep0_replacement(.read, .pending);
    try expect_ep0_replacement(.read, .publishing);
    try expect_ep0_replacement(.read, .releasing);
}

test "USBHS refuses an old EP0 listen when SETUP is pending or races the ACK write" {
    try expect_ep0_replacement(.listen, .pending);
    try expect_ep0_replacement(.listen, .publishing);
}

fn expect_setup_on_transfer_clear(comptime event: enum { completion, setup, reset, discard, no_replacement }) !void {
    const Device = Polled(.{}, .{});
    const old_setup = [8]u8{ 0x21, 0x20, 0, 0, 0, 0, 7, 0 };
    const replacement = [8]u8{ 0x21, 0x20, 0, 0, 1, 0, 7, 0 };
    const Controller = struct {
        replacements: usize = 0,
        rx_at_reset: ?u2 = null,

        pub fn on_buffer(_: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            assert(ep.num == .ep0 and ep.dir == .in);
            Device.ep_listen(itf, .ep0, 7);
        }

        pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, packet: *const types.SetupPacket) void {
            const raw: [8]u8 = @bitCast(packet.*);
            if (std.mem.eql(u8, &raw, &replacement)) {
                self.replacements += 1;
                assert(EP_Regs[0].UEP_RX_CTRL.read().RES == RES_NAK);
            } else {
                assert(event == .setup and std.mem.eql(u8, &raw, &old_setup));
            }
            Device.ep_listen(itf, .ep0, 7);
        }

        pub fn on_bus_reset(self: *@This(), _: *usb.DeviceInterface) void {
            self.rx_at_reset = EP_Regs[0].UEP_RX_CTRL.read().RES;
        }
    };
    var dev: Device = undefined;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.detached = null;
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.discard_ep0_setup = event == .discard;
    dev.ep0_status_retry = false;
    dev.control = .{ .direction = .in, .answered = true };
    dev.ep0_owned = true;
    var dma: [64]u8 align(4) = undefined;
    dma[0..8].* = old_setup;
    dev.st(.ep0, .out).buf = &dma;
    dev.st(.ep0, .in).buf = &dma;
    dev.st(.ep0, .in).tx_busy = true;
    set_rx_ctrl(0, RES_ACK, TOG_DATA1, false);
    test_poll_regs.USB_INT_ST.write(.{ .MASK_UIS_TOKEN = TOKEN_IN });
    test_poll_regs.USB_INT_FG.pending = .{
        .RB_UIF_SETUP_ACT = @intFromBool(event == .setup or event == .discard),
        .RB_UIF_BUS_RST__RB_UIF_DETECT = @intFromBool(event == .reset),
        .RB_UIF_TRANSFER = 1,
    };
    test_poll_regs.USB_INT_FG.rx_response_at_transfer_release = null;
    if (event != .no_replacement)
        test_poll_regs.USB_INT_FG.setup_on_transfer_clear = .{ .dma = dma[0..8], .bytes = replacement };
    var ctl: Controller = .{};
    dev.poll(false, &ctl);

    if (event != .no_replacement)
        try std.testing.expectEqual(@as(?u2, RES_NAK), test_poll_regs.USB_INT_FG.rx_response_at_transfer_release);
    if (event == .reset) try std.testing.expectEqual(@as(?u2, RES_NAK), ctl.rx_at_reset);
    try std.testing.expectEqual(@intFromBool(event != .no_replacement), ctl.replacements);
    const rx = EP_Regs[0].UEP_RX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, rx.RES);
    try std.testing.expectEqual(TOG_DATA1, rx.TOG);
}

test "USBHS holds EP0 OUT at NAK when replacement SETUP latches on completion clear" {
    try expect_setup_on_transfer_clear(.completion);
}

test "USBHS holds EP0 OUT at NAK when replacement SETUP latches on co-latched transfer clear" {
    try expect_setup_on_transfer_clear(.setup);
}

test "USBHS holds EP0 OUT at NAK through the reset callback when SETUP latches on transfer clear" {
    try expect_setup_on_transfer_clear(.reset);
}

test "USBHS preserves a fresh SETUP latched as a discarded SETUP's transfer is cleared" {
    try expect_setup_on_transfer_clear(.discard);
}

test "USBHS restores the OUT arm after transfer clear without a replacement SETUP" {
    try expect_setup_on_transfer_clear(.no_replacement);
}

fn expect_transfer_co_latched_with_setup(discard: bool) !void {
    const Device = Polled(.{}, .{});
    const Controller = struct {
        setups: usize = 0,
        completions: usize = 0,

        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {
            unreachable;
        }

        pub fn on_setup_req(self: *@This(), _: *usb.DeviceInterface, _: *const types.SetupPacket) void {
            self.setups += 1;
        }

        pub fn on_buffer(self: *@This(), _: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            assert(ep.num == .ep1 and ep.dir == .in);
            self.completions += 1;
        }
    };
    var setup: [8]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 18, 0 }; // GET_DESCRIPTOR
    for ([_]TestStatus{
        .{ .MASK_UIS_TOKEN = TOKEN_IN, .MASK_UIS_H_RES__MASK_UIS_ENDP = 1 },
        .{ .MASK_UIS_TOKEN = TOKEN_SETUP },
    }) |status| {
        var dev: Device = undefined;
        dev.interface = .{ .vtable = &Device.vtable };
        dev.detached = null;
        dev.endpoints = @splat(@splat(.{}));
        dev.reset_ep0_data();
        dev.control = .{};
        dev.ep0_owned = false;
        dev.discard_ep0_setup = discard;
        dev.ep0_status_retry = false;
        dev.st(.ep0, .out).buf = &setup;
        const data_in = status.MASK_UIS_TOKEN == TOKEN_IN;
        dev.st(.ep1, .in).tx_busy = data_in;
        var ctl: Controller = .{};

        test_poll_regs.USB_INT_ST.write(status);
        test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 1, .RB_UIF_TRANSFER = 1 };
        dev.poll(false, &ctl);

        try std.testing.expectEqual(@as(usize, @intFromBool(!discard)), ctl.setups);
        try std.testing.expectEqual(@as(usize, @intFromBool(data_in)), ctl.completions);
        try std.testing.expect(!dev.st(.ep1, .in).tx_busy);
        try std.testing.expectEqual(TestFlags{ .RB_UIF_SETUP_ACT = 0 }, test_poll_regs.USB_INT_FG.pending);
    }
}

test "USBHS opens and arms the hardware receive limit of the addressed endpoint" {
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    dev.detached = null;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.setup_data_transfer = .inactive;
    dev.ep0_status_retry = false;
    var buffer: [512]u8 align(4) = undefined;

    // CH32FV2x_V3x RM, Table 22-2: the 16-bit MAX_LEN registers for
    // EP2 and EP15 are at byte offsets 8 and 60 from EP0 MAX_LEN.
    for ([_]types.Endpoint.Num{ .ep2, .ep15 }, [_]usize{ 4, 30 }) |ep, word| {
        test_poll_regs.max_len_words = @splat(.{ .raw = 0 });
        dev.st(ep, .out).buf = &buffer;
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(ep), 512));
        try std.testing.expectEqual(512, test_poll_regs.max_len_words[word].raw);
        dev.interface.ep_listen(ep, 256);
        for (test_poll_regs.max_len_words, 0..) |reg, i| {
            try std.testing.expectEqual(@as(u16, if (i == word) 256 else 0), reg.raw);
        }
    }
}

test "USBHS delivers both bulk OUT packets when a busy NAK overwrites TOG_OK" {
    const Device = Polled(.{}, .{});
    const Controller = struct {
        received: [770]u8 = undefined,
        len: usize = 0,
        completions: usize = 0,

        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {
            unreachable;
        }

        pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const types.SetupPacket) void {
            unreachable;
        }

        pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            assert(ep == types.Endpoint.out(.ep2));
            self.completions += 1;
            self.len += itf.ep_readv(.ep2, &.{self.received[self.len..]});
        }

        fn send_out(dev: *Device, ctl: *@This(), pid: u2, len: u16, fill: u8, follow_up: bool) void {
            const rx = EP_Regs[2].UEP_RX_CTRL.read();
            assert(rx.RES == RES_ACK);
            const matches = rx.TOG == pid;
            if (matches) {
                @memset(dev.st(.ep2, .out).buf[0..len], fill);
                if (rx.AUTO) set_rx_ctrl(2, RES_ACK, toggle_next(pid), true);
            }
            Regs.USB_RX_LEN.raw = len;
            // A follow-up OUT reaches the SIE while TRANSFER is pending.
            // INT_BUSY NAKs it without replacing the completed payload.
            Regs.USB_INT_ST.raw = @intFromBool(matches and !follow_up);
            test_poll_regs.USB_INT_ST.write(.{ .MASK_UIS_H_RES__MASK_UIS_ENDP = 2 });
            test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 0, .RB_UIF_TRANSFER = 1 };
            dev.poll(false, ctl);
        }
    };

    var dev: Device = undefined;
    dev.detached = null;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.setup_data_transfer = .inactive;
    dev.ep0_status_retry = false;
    var dma: [512]u8 align(4) = undefined;
    dev.st(.ep2, .out).buf = &dma;
    dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep2), 512));
    dev.interface.ep_listen(.ep2, 512);
    var ctl: Controller = .{};

    Controller.send_out(&dev, &ctl, TOG_DATA0, 512, 0xA1, true);
    if (!dev.st(.ep2, .out).rx_armed) dev.interface.ep_listen(.ep2, 512);
    Controller.send_out(&dev, &ctl, TOG_DATA1, 258, 0xB2, false);

    // Before the fix both OUTs are armed and latched, but the first sees
    // overwritten status and the second mismatches the unchanged DATA0.
    try std.testing.expectEqual(2, ctl.completions);
    try std.testing.expectEqual(770, ctl.len);
    try std.testing.expectEqualSlices(u8, &@as([512]u8, @splat(0xA1)), ctl.received[0..512]);
    try std.testing.expectEqualSlices(u8, &@as([258]u8, @splat(0xB2)), ctl.received[512..]);
    try std.testing.expectEqual(RES_NAK, EP_Regs[2].UEP_RX_CTRL.read().RES);

    // A genuine retry with the old PID leaves the new listen untouched.
    dev.interface.ep_listen(.ep2, 512);
    Controller.send_out(&dev, &ctl, TOG_DATA1, 258, 0xC3, false);
    try std.testing.expectEqual(2, ctl.completions);
    try std.testing.expect(dev.st(.ep2, .out).rx_armed);
    try std.testing.expectEqual(TOG_DATA0, current_rx_tog(2));
}

test "USBHS preserves a data IN completion alongside SETUP" {
    try expect_transfer_co_latched_with_setup(false);
}

test "USBHS preserves a data IN completion when discarding SETUP" {
    try expect_transfer_co_latched_with_setup(true);
}

fn expect_reopened_endpoint_drops_old_completion(comptime dir: types.Dir) !void {
    const Device = Polled(.{}, .{});
    const Controller = struct {
        close_first: bool,
        completions: usize = 0,

        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {
            unreachable;
        }

        pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, _: *const types.SetupPacket) void {
            if (self.close_first) itf.vtable.ep_close_all.?(itf);
            itf.ep_open(&.{
                .endpoint = .{ .num = .ep1, .dir = dir },
                .attributes = .{ .transfer_type = .Bulk, .usage = .data },
                .max_packet_size = .from(64),
                .interval = 0,
            });
            switch (dir) {
                .out => itf.ep_listen(.ep1, 64),
                .in => assert(itf.ep_writev(.ep1, &.{"new"}) == 3),
            }
        }

        pub fn on_buffer(self: *@This(), _: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            assert(ep.num == .ep1 and ep.dir == dir);
            self.completions += 1;
        }
    };
    var setup: [8]u8 align(4) = .{ 0, 9, 1, 0, 0, 0, 0, 0 }; // SET_CONFIGURATION(1)
    var data: [64]u8 align(4) = @splat(0xA1);
    for ([_]bool{ false, true }) |close_first| {
        var dev: Device = undefined;
        dev.detached = null;
        dev.interface = .{ .vtable = &Device.vtable };
        dev.endpoints = @splat(@splat(.{}));
        dev.reset_ep0_data();
        dev.control = .{};
        dev.ep0_owned = false;
        dev.discard_ep0_setup = false;
        dev.ep0_status_retry = false;
        dev.st(.ep0, .out).buf = &setup;
        const ep = dev.st(.ep1, dir);
        ep.buf = &data;
        ep.rx_armed = dir == .out;
        ep.tx_busy = dir == .in;
        var ctl: Controller = .{ .close_first = close_first };

        const token = if (dir == .out) TOKEN_OUT else TOKEN_IN;
        test_poll_regs.USB_INT_ST.write(.{ .MASK_UIS_TOKEN = token, .MASK_UIS_H_RES__MASK_UIS_ENDP = 1 });
        Regs.USB_RX_LEN.raw = 4;
        Regs.USB_INT_ST.raw = 1; // TOG_OK
        test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 1, .RB_UIF_TRANSFER = 1 };
        dev.poll(false, &ctl);

        try std.testing.expectEqual(0, ctl.completions);
        try std.testing.expectEqual(0, ep.rx_last_len);
        try std.testing.expect(if (dir == .out) ep.rx_armed else ep.tx_busy);
        try std.testing.expectEqual(TOG_DATA0, if (dir == .out) current_rx_tog(1) else current_tx_tog(1));
        try std.testing.expectEqual(TestFlags{ .RB_UIF_SETUP_ACT = 0 }, test_poll_regs.USB_INT_FG.pending);

        // The first accepted OUT of the new configuration advances DATA0.
        if (dir == .out) set_rx_ctrl(1, RES_ACK, TOG_DATA1, true);
        test_poll_regs.USB_INT_FG.pending.RB_UIF_TRANSFER = 1;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.completions);
    }
}

test "USBHS drops the old OUT completion when SETUP reopens and rearms the endpoint" {
    try expect_reopened_endpoint_drops_old_completion(.out);
}

test "USBHS drops the old IN completion when SETUP reopens and rearms the endpoint" {
    try expect_reopened_endpoint_drops_old_completion(.in);
}

test "USBHS acknowledges a retried control read status OUT" {
    const Device = Polled(.{}, .{});
    const Controller = struct {
        completions: usize = 0,

        pub fn on_buffer(self: *@This(), _: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            std.debug.assert(ep.dir == .in and ep.num == .ep0);
            self.completions += 1;
        }
    };
    var dev: Device = undefined;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.detached = null;
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.discard_ep0_setup = false;
    dev.ep0_status_retry = false;
    dev.control = .{ .direction = .in };
    dev.ep0_owned = true;
    test_poll_regs.USB_INT_FG = .{};
    var tx: [64]u8 align(4) = undefined;
    dev.st(.ep0, .in).buf = &tx;
    set_rx_ctrl(0, RES_NAK, TOG_DATA1, false);
    _ = Device.ep_writev(&dev.interface, .ep0, &.{"response"});

    var ctl: Controller = .{};
    dev.handle_in(0, &ctl);
    Regs.USB_RX_LEN.raw = 0;
    Regs.USB_INT_ST.raw = 1;
    dev.handle_out(0, &ctl);
    const rx = EP_Regs[0].UEP_RX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, rx.RES);
    try std.testing.expectEqual(TOG_DATA0, rx.TOG);

    Regs.USB_INT_ST.raw = 0; // The host repeats DATA1 after losing the ACK.
    dev.handle_out(0, &ctl);
    try std.testing.expectEqual(rx, EP_Regs[0].UEP_RX_CTRL.read());
    try std.testing.expectEqual(1, ctl.completions);
    // The status OUT completed the read.
    try std.testing.expect(!dev.ep0_owned);

    for ([_]u2{ 1, 2 }) |reads| {
        dev.ep0_owned = true;
        set_rx_ctrl(0, RES_ACK, TOG_DATA1, false);
        test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 0, .RB_UIF_TRANSFER = 1 };
        test_poll_regs.USB_INT_FG.reads_until_setup = reads;
        Regs.USB_INT_ST.raw = 1; // The original status OUT matched.
        dev.handle_out(0, &ctl);
        try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
        try std.testing.expectEqual(1, test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT);
        try std.testing.expectEqual(1, ctl.completions);
    }
    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_SETUP_ACT = 0 };
}

test "USBHS keeps the control read status retry arm through later transfer releases" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 18, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR(18)
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, &ctl);
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.buffers);

    // Status OUT: the read completes and the retry arm is published.
    Regs.USB_RX_LEN.raw = 0;
    Regs.USB_INT_ST.raw = 1;
    test_transfer(TOKEN_OUT, 0);
    dev.poll(false, &ctl);
    try std.testing.expect(!dev.ep0_owned);
    try std.testing.expectEqual(RES_ACK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    try std.testing.expectEqual(TOG_DATA0, EP_Regs[0].UEP_RX_CTRL.read().TOG);

    // The host lost the ACK and repeats DATA1; TOG_OK filters it and the arm stays.
    Regs.USB_INT_ST.raw = 0;
    test_transfer(TOKEN_OUT, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_ACK, EP_Regs[0].UEP_RX_CTRL.read().RES);

    // An unrelated data endpoint's completion leaves the arm in place.
    test_transfer(TOKEN_IN, 1);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_ACK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    test_poll_regs.USB_INT_FG = .{};
}

test "USBHS reset ends the control read status retry arm" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 18, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR(18)
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, &ctl);
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, &ctl);
    Regs.USB_RX_LEN.raw = 0;
    Regs.USB_INT_ST.raw = 1;
    test_transfer(TOKEN_OUT, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_ACK, EP_Regs[0].UEP_RX_CTRL.read().RES);

    test_poll_regs.USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    test_transfer(TOKEN_IN, 1);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    Regs.USB_INT_ST.raw = 0;
}

fn test_device(comptime Device: type, ep0: []align(4) u8) Device {
    var dev: Device = undefined;
    dev.detached = null;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.endpoints = @splat(@splat(.{}));
    dev.reset_ep0_data();
    dev.control = .{};
    dev.ep0_owned = false;
    dev.discard_ep0_setup = false;
    dev.ep0_status_retry = false;
    dev.setup_data_transfer = .inactive;
    dev.reset_ep0_data();
    dev.st(.ep0, .out).buf = ep0;
    dev.st(.ep0, .in).buf = ep0;
    test_poll_regs.USB_INT_FG = .{};
    test_poll_regs.before_sample = null;
    test_poll_regs.after_ep0_tx_ack = null;
    test_settle_clock = .{};
    set_tx_ctrl(0, RES_NAK, TOG_DATA0, false);
    set_rx_ctrl(0, RES_NAK, TOG_DATA0, false);
    test_poll_regs.ep0_stalls = 0;
    return dev;
}

/// Latches one transaction for `poll`: CH32FV2x_V3x RM v2.5 §22.2.1.9, USB_INT_ST.
fn test_transfer(token: u2, ep: u4) void {
    test_poll_regs.USB_INT_ST.write(.{ .MASK_UIS_TOKEN = token, .MASK_UIS_H_RES__MASK_UIS_ENDP = ep });
    test_poll_regs.USB_INT_FG.pending.RB_UIF_TRANSFER = 1;
}

/// Records what the HAL hands the controller for EP0.
const TestEp0Controller = struct {
    request: enum { reply, ack, listen, refuse } = .reply,
    requests: [4][8]u8 = undefined,
    setups: usize = 0,
    status_in: usize = 0,
    buffers: usize = 0,
    written: ?types.PacketLength = null,

    pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, packet: *const types.SetupPacket) void {
        self.requests[self.setups] = @bitCast(packet.*);
        self.setups += 1;
        switch (self.request) {
            .reply => self.written = itf.ep_writev(.ep0, &.{&@as([64]u8, @splat(0xA1))}),
            .ack => self.written = itf.ep_writev(.ep0, &.{""}),
            .listen => itf.ep_listen(.ep0, 64),
            .refuse => {},
        }
    }

    pub fn on_ep0_status_in(self: *@This(), _: *usb.DeviceInterface) void {
        self.status_in += 1;
    }

    pub fn on_buffer(self: *@This(), _: *usb.DeviceInterface, comptime _: types.Endpoint) void {
        self.buffers += 1;
    }

    pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
};

test "USBHS open and reset leave EP0 OUT at NAK" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = undefined;
    var dev = test_device(Device, &buf);
    test_poll_regs.ep0_dma.raw = 0x20000000;
    for ([_]types.Endpoint{ .out(.ep0), .in(.ep0) }) |endpoint| {
        set_rx_ctrl(0, RES_ACK, TOG_DATA1, false);
        Device.ep_open(&dev.interface, &.{
            .endpoint = endpoint,
            .max_packet_size = .from(64),
            .attributes = .{ .transfer_type = .Control, .usage = .data },
            .interval = 0,
        });
        if (endpoint.dir == .out) try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    }
    set_rx_ctrl(0, RES_ACK, TOG_DATA1, false);
    dev.on_bus_reset_local();
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
}

test "USBHS status IN commits the address once and leaves EP0 OUT closed" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0, 5, 9, 0, 0, 0, 0, 0 } ++ @as([56]u8, @splat(0)); // SET_ADDRESS(9)
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{ .request = .ack };
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_ACK, EP_Regs[0].UEP_TX_CTRL.read().RES);

    for (0..2) |_| {
        test_transfer(TOKEN_IN, 0);
        dev.poll(false, &ctl);
    }
    try std.testing.expectEqual(1, ctl.status_in);
    try std.testing.expectEqual(0, ctl.buffers);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
}

const hs_get_descriptor = [8]u8{ 0x80, 6, 0, 1, 0, 0, 18, 0 };
const hs_set_address = [8]u8{ 0, 5, 9, 0, 0, 0, 0, 0 };
const hs_set_configuration = [8]u8{ 0, 9, 1, 0, 0, 0, 0, 0 };
const hs_set_line_coding = [8]u8{ 0x21, 0x20, 0, 0, 0, 0, 7, 0 };
/// SET_REPORT(Output) with a 72-byte report: one full packet and one of 8 bytes.
const hs_set_report_72 = [8]u8{ 0x21, 0x09, 0, 2, 0, 0, 72, 0 };
const hs_line_coding = [7]u8{ 0x80, 0x25, 0, 0, 0, 0, 8 };
const hs_report_72: [72]u8 = blk: {
    var bytes: [72]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 7 + 1);
    break :blk bytes;
};

/// EP0's DMA buffer, shared by both directions as `ep_open` shares it.
var hs_ep0: [64]u8 align(4) = undefined;

fn hs_ep0_device(comptime Device: type) Device {
    @memset(&hs_ep0, 0);
    Regs.USB_INT_ST.raw = 0;
    return test_device(Device, &hs_ep0);
}

/// The host's SETUP: its bytes DMA-written into the EP0 buffer, then SETUP_ACT.
fn hs_host_setup(dev: anytype, ctl: anytype, bytes: [8]u8) void {
    @memcpy(hs_ep0[0..8], &bytes);
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, ctl);
}

/// One EP0 OUT packet: DMA-written, with its RX_LEN and TOG_OK, then its TRANSFER.
fn hs_host_out0(dev: anytype, ctl: anytype, bytes: []const u8, tog_ok: bool) void {
    @memcpy(hs_ep0[0..bytes.len], bytes);
    Regs.USB_RX_LEN.raw = @intCast(bytes.len);
    Regs.USB_INT_ST.raw = @intFromBool(tog_ok);
    test_transfer(TOKEN_OUT, 0);
    dev.poll(false, ctl);
    Regs.USB_INT_ST.raw = 0;
}

fn hs_host_in0(dev: anytype, ctl: anytype) void {
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, ctl);
}

fn hs_rx() @TypeOf(EP_Regs[0].UEP_RX_CTRL.read()) {
    return EP_Regs[0].UEP_RX_CTRL.read();
}

fn hs_tx() @TypeOf(EP_Regs[0].UEP_TX_CTRL.read()) {
    return EP_Regs[0].UEP_TX_CTRL.read();
}

/// EP0 as a hook saw it inside a callback.
const HsHoldSeen = struct { transfer: u1, tx: u2, tx_tog: u2, rx: u2 };
var hs_hold_seen: ?HsHoldSeen = null;

fn hs_record_hold() void {
    hs_hold_seen = .{
        .transfer = test_poll_regs.USB_INT_FG.pending.RB_UIF_TRANSFER,
        .tx = hs_tx().RES,
        .tx_tog = hs_tx().TOG,
        .rx = hs_rx().RES,
    };
}

/// A SETUP's bytes DMA-written into the EP0 buffer, its SETUP_ACT not yet latched.
fn hs_dma_set_address() void {
    @memcpy(hs_ep0[0..8], &hs_set_address);
}

fn hs_dma_set_configuration() void {
    @memcpy(hs_ep0[0..8], &hs_set_configuration);
}

fn hs_latch_setup_flag() void {
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
}

/// A replacement SETUP: its DMA write and its SETUP_ACT latch.
fn hs_latch_set_address() void {
    hs_dma_set_address();
    hs_latch_setup_flag();
}

fn hs_rx_tog_data0() void {
    set_rx_ctrl(0, hs_rx().RES, TOG_DATA0, false);
}

fn hs_rx_tog_data1() void {
    set_rx_ctrl(0, hs_rx().RES, TOG_DATA1, false);
}

fn hs_tx_tog_data0() void {
    set_tx_ctrl(0, hs_tx().RES, TOG_DATA0, false);
}

var hs_ticks_seen: ?u64 = null;

fn hs_record_ticks() void {
    hs_ticks_seen = test_settle_clock.ticks;
}

/// A control write's SETUP through `poll`, which must leave its first listen armed.
fn hs_write_setup(dev: anytype, ctl: *usb_detach.testing.Writer, setup: [8]u8) !void {
    hs_host_setup(dev, ctl, setup);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(RES_ACK, hs_rx().RES);
    try std.testing.expectEqual(TOG_DATA1, hs_rx().TOG);
}

/// Both EP0 directions at NAK when the capture's TRANSFER was released, and no STALL
/// written for it.
fn hs_expect_retired() !void {
    try std.testing.expectEqual(@as(?u2, RES_NAK), test_poll_regs.USB_INT_FG.tx_response_at_transfer_release);
    try std.testing.expectEqual(@as(?u2, RES_NAK), test_poll_regs.USB_INT_FG.rx_response_at_transfer_release);
    try std.testing.expectEqual(0, test_poll_regs.ep0_stalls);
}

test "USBHS delivers an EP0 OUT capture once after a clean post-copy check" {
    const Device = Polled(.{}, .{});
    var dev = hs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .after_answer = hs_record_hold };
    try hs_write_setup(&dev, &ctl, hs_set_line_coding);

    hs_hold_seen = null;
    hs_host_out0(&dev, &ctl, &hs_line_coding, true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &hs_line_coding, ctl.data[0..ctl.len]);
    // Status IN was published inside the held TRANSFER, before its W1C.
    try std.testing.expectEqual(HsHoldSeen{ .transfer = 1, .tx = RES_ACK, .tx_tog = TOG_DATA1, .rx = RES_NAK }, hs_hold_seen.?);
    try std.testing.expectEqual(0, EP_Regs[0].UEP_T_LEN.raw);
    try std.testing.expectEqual(0, test_poll_regs.USB_INT_FG.pending.RB_UIF_TRANSFER);

    hs_host_in0(&dev, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(0, test_poll_regs.ep0_stalls);
}

test "USBHS retires an EP0 OUT capture when SETUP_ACT latches after its copy" {
    const Device = Polled(.{}, .{});
    var dev = hs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try hs_write_setup(&dev, &ctl, hs_set_line_coding);

    // The replacement's DMA write lands before the copy, and its SETUP_ACT latches
    // just after it, as the settle wait starts.
    test_poll_regs.before_sample = .{ .nth = 1, .action = hs_dma_set_address };
    test_settle_clock.on_read = .{ .nth = 1, .action = hs_latch_setup_flag };
    hs_host_out0(&dev, &ctl, &hs_line_coding, true);
    try std.testing.expectEqual(0, ctl.packets);
    try hs_expect_retired();
    // The SETUP_ACT branch then serves the replacement with its own bytes.
    try std.testing.expectEqualSlices([8]u8, &.{ hs_set_line_coding, hs_set_address }, ctl.requests[0..ctl.setups]);
}

test "USBHS retires an EP0 OUT capture whose second sample differs with SETUP_ACT clear" {
    const Device = Polled(.{}, .{});
    var dev = hs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try hs_write_setup(&dev, &ctl, hs_set_line_coding);

    test_poll_regs.before_sample = .{ .nth = 2, .action = hs_dma_set_address };
    hs_host_out0(&dev, &ctl, &hs_line_coding, true);
    try std.testing.expectEqual(0, ctl.packets);
    try hs_expect_retired();
    try std.testing.expect(!dev.ep0_owned);

    // The DMA write's latch appears later; that SETUP is served with its bytes.
    hs_latch_setup_flag();
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{ hs_set_line_coding, hs_set_address }, ctl.requests[0..ctl.setups]);
}

test "USBHS SETUP_ACT branch never dispatches the previous EP0 bytes" {
    const Device = Polled(.{}, .{});
    {
        // SETUP_ACT latches first; the SETUP's DMA write follows within the interval.
        var dev = hs_ep0_device(Device);
        var ctl: TestEp0Controller = .{ .request = .refuse };
        @memcpy(hs_ep0[0..8], &hs_get_descriptor);
        test_settle_clock.on_read = .{ .nth = 10, .action = hs_dma_set_address };
        hs_latch_setup_flag();
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{hs_set_address}, ctl.requests[0..ctl.setups]);
    }
    {
        // The two copies differ: dropped undispatched.
        var dev = hs_ep0_device(Device);
        var ctl: TestEp0Controller = .{ .request = .refuse };
        test_poll_regs.before_sample = .{ .nth = 2, .action = hs_dma_set_configuration };
        hs_host_setup(&dev, &ctl, hs_get_descriptor);
        try std.testing.expectEqual(0, ctl.setups);
        try std.testing.expectEqual(RES_NAK, hs_rx().RES);
        try std.testing.expectEqual(RES_NAK, hs_tx().RES);
    }
    {
        // The residual edge: a DMA write later than the interval leaves the previous
        // bytes to be dispatched.
        var dev = hs_ep0_device(Device);
        var ctl: TestEp0Controller = .{ .request = .refuse };
        @memcpy(hs_ep0[0..8], &hs_get_descriptor);
        test_settle_clock.on_read = .{ .nth = 2 * (usbhs_ep0_settle_us + 2), .action = hs_dma_set_address };
        hs_latch_setup_flag();
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{hs_get_descriptor}, ctl.requests[0..ctl.setups]);
    }
}

test "USBHS control-write status IN keeps a SETUP latched after the ZLP arm" {
    const Device = Polled(.{}, .{});
    var dev = hs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try hs_write_setup(&dev, &ctl, hs_set_line_coding);

    test_poll_regs.after_ep0_tx_ack = hs_latch_set_address;
    hs_host_out0(&dev, &ctl, &hs_line_coding, true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try hs_expect_retired();
    // A zero-length status copied nothing over that SETUP: it is dispatched.
    try std.testing.expectEqualSlices([8]u8, &.{ hs_set_line_coding, hs_set_address }, ctl.requests[0..ctl.setups]);
    try std.testing.expectEqual(0, ctl.status_in);
}

test "USBHS retires an EP0 OUT capture when SETUP_ACT latches after the settle interval re-read starts" {
    const Device = Polled(.{}, .{});
    {
        var dev = hs_ep0_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        try hs_write_setup(&dev, &ctl, hs_set_line_coding);

        // The first post-copy read and the second sample have passed; the latch comes
        // during the wait for the delayed read.
        test_settle_clock.on_read = .{ .nth = 5, .action = hs_latch_set_address };
        hs_host_out0(&dev, &ctl, &hs_line_coding, true);
        try std.testing.expectEqual(0, ctl.packets);
        try hs_expect_retired();
        try std.testing.expectEqualSlices([8]u8, &.{ hs_set_line_coding, hs_set_address }, ctl.requests[0..ctl.setups]);
    }
    {
        // The residual edge: a latch after the delayed read. The capture is delivered,
        // its status is not published, and the replacement is served.
        var dev = hs_ep0_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .after_read = hs_latch_set_address };
        try hs_write_setup(&dev, &ctl, hs_set_line_coding);
        hs_host_out0(&dev, &ctl, &hs_line_coding, true);
        try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
        try hs_expect_retired();
        try std.testing.expectEqualSlices([8]u8, &.{ hs_set_line_coding, hs_set_address }, ctl.requests[0..ctl.setups]);
    }
}

test "USBHS delivers a multi-packet control write packet by packet" {
    const Device = Polled(.{}, .{});
    var dev = hs_ep0_device(Device);
    // Each listen finds R_TOG at the wrong PID and writes the expected one.
    var ctl: usb_detach.testing.Writer = .{
        .listens = &.{ 64, 64 },
        .during_setup = hs_rx_tog_data0,
        .after_read = hs_rx_tog_data1,
    };
    try hs_write_setup(&dev, &ctl, hs_set_report_72);

    hs_host_out0(&dev, &ctl, hs_report_72[0..64], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(RES_ACK, hs_rx().RES);
    try std.testing.expectEqual(TOG_DATA0, hs_rx().TOG);

    hs_host_out0(&dev, &ctl, hs_report_72[64..], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &hs_report_72, ctl.data[0..ctl.len]);
    try std.testing.expectEqual(RES_ACK, hs_tx().RES);
    hs_host_in0(&dev, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
}

test "USBHS STALLs a data packet longer than its listen" {
    const Device = Polled(.{}, .{});
    var dev = hs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 8 } };
    try hs_write_setup(&dev, &ctl, hs_set_report_72);
    hs_host_out0(&dev, &ctl, hs_report_72[0..64], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(RES_ACK, hs_rx().RES);

    hs_host_out0(&dev, &ctl, hs_report_72[63..], true);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(RES_STALL, hs_rx().RES);
    try std.testing.expectEqual(RES_STALL, hs_tx().RES);
}

test "USBHS keeps a listen armed after a packet without TOG_OK" {
    const Device = Polled(.{}, .{});
    var dev = hs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try hs_write_setup(&dev, &ctl, hs_set_report_72);
    hs_host_out0(&dev, &ctl, hs_report_72[0..64], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(TOG_DATA0, hs_rx().TOG);

    // The host lost the ACK and sends the first packet again, as DATA1.
    hs_host_out0(&dev, &ctl, hs_report_72[0..64], false);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(RES_ACK, hs_rx().RES);
    try std.testing.expectEqual(TOG_DATA0, hs_rx().TOG);

    hs_host_out0(&dev, &ctl, hs_report_72[64..], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &hs_report_72, ctl.data[0..ctl.len]);
}

test "USBHS control-write status IN sets T_TOG to DATA1" {
    const Device = Polled(.{}, .{});
    // A single-packet write whose T_TOG reads DATA0 before its status, and a control.
    for ([_]?*const fn () void{ hs_tx_tog_data0, null }) |flip| {
        var dev = hs_ep0_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .after_read = flip };
        try hs_write_setup(&dev, &ctl, hs_set_line_coding);
        hs_host_out0(&dev, &ctl, &hs_line_coding, true);
        try std.testing.expectEqual(1, ctl.packets);
        try std.testing.expectEqual(RES_ACK, hs_tx().RES);
        try std.testing.expectEqual(TOG_DATA1, hs_tx().TOG);
    }
    // A no-data request whose T_TOG reads DATA0 after the SETUP_ACT branch's write.
    var dev = hs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .during_setup = hs_tx_tog_data0 };
    hs_host_setup(&dev, &ctl, hs_set_configuration);
    try std.testing.expectEqual(RES_ACK, hs_tx().RES);
    try std.testing.expectEqual(TOG_DATA1, hs_tx().TOG);
}

test "USBHS waits the settle interval on a timer" {
    const Device = Polled(.{}, .{});
    {
        // The SETUP_ACT branch's first copy comes only after the interval.
        var dev = hs_ep0_device(Device);
        var ctl: TestEp0Controller = .{ .request = .refuse };
        hs_ticks_seen = null;
        test_poll_regs.before_sample = .{ .nth = 1, .action = hs_record_ticks };
        hs_host_setup(&dev, &ctl, hs_get_descriptor);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expect(hs_ticks_seen != null and hs_ticks_seen.? > usbhs_ep0_settle_us);
    }
    {
        // The capture's delayed re-read comes only after the counter read that ends the
        // interval: a latch at that read retires the capture.
        var dev = hs_ep0_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        try hs_write_setup(&dev, &ctl, hs_set_line_coding);
        // The deadline's own read, then one read per tick until the interval and its
        // extra tick have passed.
        test_settle_clock.on_read = .{ .nth = usbhs_ep0_settle_us + 2, .action = hs_latch_set_address };
        hs_host_out0(&dev, &ctl, &hs_line_coding, true);
        try std.testing.expectEqual(0, ctl.packets);
        try hs_expect_retired();
    }
    {
        // HAL time stopped: the SETUP_ACT branch dispatches nothing.
        var dev = hs_ep0_device(Device);
        var ctl: TestEp0Controller = .{ .request = .refuse };
        test_settle_clock.running = false;
        hs_host_setup(&dev, &ctl, hs_get_descriptor);
        try std.testing.expectEqual(0, ctl.setups);
        try std.testing.expectEqual(RES_NAK, hs_rx().RES);
        try std.testing.expectEqual(RES_NAK, hs_tx().RES);
    }
    {
        // HAL time stopped after the SETUP: the capture is retired undelivered.
        var dev = hs_ep0_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        try hs_write_setup(&dev, &ctl, hs_set_line_coding);
        test_settle_clock.running = false;
        hs_host_out0(&dev, &ctl, &hs_line_coding, true);
        try std.testing.expectEqual(0, ctl.packets);
        try hs_expect_retired();
    }
}

test "USBHS refuses EP0 publication outside an owned transfer" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = undefined;
    var dev = test_device(Device, &buf);
    try std.testing.expectEqual(0, Device.ep_writev(&dev.interface, .ep0, &.{"stale"}));
    Device.ep_listen(&dev.interface, .ep0, 64);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    try std.testing.expect(!dev.st(.ep0, .in).tx_busy);
}

fn expect_latest_setup_dispatched(comptime when: enum { on_clear, after_copy, transfer_only }) !void {
    const Device = Polled(.{}, .{});
    const first = [8]u8{ 0x80, 6, 0, 1, 0, 0, 18, 0 }; // GET_DESCRIPTOR
    const latest = [8]u8{ 0x80, 6, 0, 2, 0, 0, 9, 0 }; // GET_DESCRIPTOR(configuration)
    var buf: [64]u8 align(4) = first ++ @as([56]u8, @splat(0));
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{ .request = .refuse };
    switch (when) {
        // The replacement is received after the first SETUP's sample and before
        // its SETUP_ACT is cleared: that clear erases the replacement's latch.
        .on_clear => {
            test_poll_regs.USB_INT_FG.setup_on_setup_clear = .{ .dma = buf[0..8], .bytes = latest };
            test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
        },
        // The replacement latches on the first read after the copy.
        .after_copy => {
            test_poll_regs.USB_INT_FG.setup_on_read = .{ .dma = buf[0..8], .bytes = latest };
            test_poll_regs.USB_INT_FG.reads_until_setup = 2;
            test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
        },
        // The first SETUP is reported through TRANSFER alone.
        .transfer_only => {
            test_poll_regs.USB_INT_FG.setup_on_read = .{ .dma = buf[0..8], .bytes = latest };
            test_poll_regs.USB_INT_FG.reads_until_setup = 2;
            test_transfer(TOKEN_SETUP, 0);
        },
    }
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{latest}, ctl.requests[0..ctl.setups]);
    try std.testing.expectEqual(TestFlags{ .RB_UIF_SETUP_ACT = 0 }, test_poll_regs.USB_INT_FG.pending);
}

test "USBHS dispatches the latest SETUP when a replacement lands before SETUP_ACT is cleared" {
    try expect_latest_setup_dispatched(.on_clear);
}

test "USBHS discards a SETUP copy when a replacement latches after it" {
    try expect_latest_setup_dispatched(.after_copy);
}

test "USBHS defers a TRANSFER-only SETUP to a SETUP_ACT latched after its copy" {
    try expect_latest_setup_dispatched(.transfer_only);
}

test "USBHS withdraws an EP0 IN arm when SETUP latches after the TX write" {
    const Device = Polled(.{}, .{});
    const first = [8]u8{ 0x80, 6, 0, 1, 0, 0, 18, 0 }; // GET_DESCRIPTOR
    var buf: [64]u8 align(4) = first ++ @as([56]u8, @splat(0));
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    // Reads: the poll pass, the post-copy resample, then in `ep_writev` the
    // currentness check, the check after the copy, the read-status RX check and
    // the check after the TX write.
    test_poll_regs.USB_INT_FG.reads_until_setup = 6;
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
    try std.testing.expect(!dev.st(.ep0, .in).tx_busy);
    // The copy may have overwritten the replacement's bytes: it is dropped and the
    // host retries it.
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
}

test "USBHS FIFO overflow retires the owned EP0 transfer before a co-latched completion" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 255, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(@as(?types.PacketLength, 64), ctl.written);

    test_transfer(TOKEN_IN, 0);
    test_poll_regs.USB_INT_FG.pending.RB_UIF_FIFO_OV = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.buffers);
    try std.testing.expectEqual(RES_STALL, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(RES_STALL, EP_Regs[0].UEP_RX_CTRL.read().RES);
}

test "USBHS reset release never restores a saved EP0 OUT ACK" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 18, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_ACK, EP_Regs[0].UEP_RX_CTRL.read().RES);

    test_transfer(TOKEN_IN, 0);
    test_poll_regs.USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(0, ctl.buffers);
}

test "USBHS refuses to reopen EP0 during an owned transfer" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 255, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, &ctl);
    const tx = EP_Regs[0].UEP_TX_CTRL.raw;
    const rx = EP_Regs[0].UEP_RX_CTRL.raw;
    const tx_len = EP_Regs[0].UEP_T_LEN.raw;
    for ([_]types.Endpoint{ .out(.ep0), .in(.ep0) }) |endpoint| {
        Device.ep_open(&dev.interface, &.{
            .endpoint = endpoint,
            .max_packet_size = .from(64),
            .attributes = .{ .transfer_type = .Control, .usage = .data },
            .interval = 0,
        });
    }
    try std.testing.expectEqual(tx, EP_Regs[0].UEP_TX_CTRL.raw);
    try std.testing.expectEqual(rx, EP_Regs[0].UEP_RX_CTRL.raw);
    try std.testing.expectEqual(tx_len, EP_Regs[0].UEP_T_LEN.raw);
    try std.testing.expect(dev.st(.ep0, .in).tx_busy);
}

/// One SETUP through `poll`, with nothing after it.
fn hs_setup_only(dev: anytype, probe: anytype, packet: types.SetupPacket) void {
    @memcpy(dev.st(.ep0, .out).buf[0..8], std.mem.asBytes(&packet));
    test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
    dev.poll(false, probe);
}

/// One SETUP through `poll`, and its status IN if the request was answered.
fn hs_setup(dev: anytype, probe: anytype, packet: types.SetupPacket) void {
    hs_setup_only(dev, probe, packet);
    if (EP_Regs[0].UEP_TX_CTRL.read().RES != RES_ACK) return;
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, probe);
}

/// A bus reset and SET_CONFIGURATION(1) through `poll`.
fn hs_enumerate(dev: anytype, probe: anytype) void {
    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1, .RB_UIF_SETUP_ACT = 0 };
    dev.poll(false, probe);
    hs_setup(dev, probe, usb_detach.testing.set_configuration(1));
}

/// One OUT packet the host sent to `ep`, through `poll`. The SIE advances the
/// automatic toggle of a bulk OUT on success (RM v2.5 §22.2.2.10).
fn hs_out(dev: anytype, probe: anytype, ep: u4, data: []const u8) void {
    const rx = EP_Regs[ep].UEP_RX_CTRL.read();
    @memcpy(dev.st(@fromBackingInt(ep), .out).buf[0..data.len], data);
    if (rx.AUTO) set_rx_ctrl(ep, rx.RES, toggle_next(rx.TOG), true);
    Regs.USB_RX_LEN.raw = @intCast(data.len);
    Regs.USB_INT_ST.raw = 1; // TOG_OK
    test_transfer(TOKEN_OUT, ep);
    dev.poll(false, probe);
}

/// The register and buffer state when the controller callback that detached returned.
var hs_sentinel: struct {
    /// EP0's TX and RX responses as the callback left them.
    ep0: [2]u2,
    regs: @TypeOf(test_poll_regs),
    ep: @TypeOf(microzig.testing_io.hs_ep_regs),
    pool: [max_buffer_pool_size]u8,
} = undefined;
var hs_sentinel_pool: []const u8 = &.{};

/// Marks every flag pending and fills the endpoint registers and DMA buffers with a
/// pattern no HAL write produces, so that any write after the callback shows, and
/// records the state the stopped controller must keep until its fresh init.
fn hs_sentinel_arm() void {
    hs_sentinel.ep0 = .{ EP_Regs[0].UEP_TX_CTRL.read().RES, EP_Regs[0].UEP_RX_CTRL.read().RES };
    @memset(&microzig.testing_io.hs_ep_regs, 0xa5);
    @memset(@constCast(hs_sentinel_pool), 0xa5);
    test_poll_regs.USB_INT_FG.pending = @bitCast(@as(u8, 0x3f));
    test_poll_regs.USB_INT_FG.reads = 0;
    hs_sentinel.regs = test_poll_regs;
    hs_sentinel.ep = microzig.testing_io.hs_ep_regs;
    @memcpy(hs_sentinel.pool[0..hs_sentinel_pool.len], hs_sentinel_pool);
}

fn hs_sentinel_check() !void {
    try std.testing.expectEqualDeep(hs_sentinel.regs, test_poll_regs);
    try std.testing.expectEqualSlices(u8, &hs_sentinel.ep, &microzig.testing_io.hs_ep_regs);
    try std.testing.expectEqualSlices(u8, hs_sentinel.pool[0..hs_sentinel_pool.len], hs_sentinel_pool);
}

test "USBHS DTR fall with OUT and IN data pending detaches, holds the bus and reattaches fresh" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    var probe: t.Probe = .{};
    hs_enumerate(&dev, &probe);
    hs_setup(&dev, &probe, t.line_state(true));
    try std.testing.expectEqual(t.Phase.open, probe.serial().?.session().phase);

    const out_ep = probe.bulk().out;
    const in_ep = probe.bulk().in;
    // The host sent OUT data nobody read, and IN data is armed that the host never took.
    hs_out(&dev, &probe, out_ep, "old out");
    try std.testing.expectEqual(6, probe.serial().?.write("old in"));
    try std.testing.expect(probe.serial().?.flush());
    try std.testing.expectEqual(RES_ACK, EP_Regs[in_ep].UEP_TX_CTRL.read().RES);

    usb_detach.test_now_us = 1000;
    hs_sentinel_pool = &dev.pool;
    probe.after_setup = hs_sentinel_arm;
    const setups = probe.setups;
    const buffers = probe.buffers;
    hs_setup_only(&dev, &probe, t.line_state(false));
    probe.after_setup = null;
    try std.testing.expectEqual(setups + 1, probe.setups);
    try hs_sentinel_check();

    // SIE reset and released, DMA off and the pull-up removed (RM v2.5 §22.2.1.1), with
    // every interrupt masked (§22.2.1.2).
    try std.testing.expectEqual(0, test_poll_regs.USB_CTRL.raw);
    try std.testing.expectEqual(0, test_poll_regs.USB_INT_EN.raw);
    // No EP0 reply or STALL inside the request either.
    try std.testing.expectEqual([2]u2{ RES_NAK, RES_NAK }, hs_sentinel.ep0);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expect(probe.serial() == null);

    // The pull-up stays off for at least the minimum, and nothing is touched meanwhile.
    usb_detach.test_now_us = 1000 + usb_detach.min_hold_us;
    dev.poll(false, &probe);
    try hs_sentinel_check();

    // A latch left from before the stop is consumed by the fresh init, not dispatched.
    test_poll_regs.USB_INT_FG.pending = .{ .RB_UIF_TRANSFER = 1, .RB_UIF_SETUP_ACT = 1 };
    usb_detach.test_now_us += 1;
    dev.poll(false, &probe);
    try std.testing.expectEqual(TestFlags{ .RB_UIF_SETUP_ACT = 0 }, test_poll_regs.USB_INT_FG.pending);
    try std.testing.expectEqual(buffers, probe.buffers);
    try std.testing.expectEqual(setups + 1, probe.setups);
    const fresh = test_poll_regs.USB_CTRL.read();
    try std.testing.expectEqual(0, fresh.RB_UC_RST_SIE);
    try std.testing.expectEqual(1, fresh.RB_UC_DEV_PU_EN);
    try std.testing.expectEqual(1, fresh.RB_UC_DMA_EN);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(dev.interface.retire_by_detach);
    try std.testing.expect(!dev.ep0_owned);
    try std.testing.expect(!dev.discard_ep0_setup);
    try std.testing.expectEqual(.inactive, dev.setup_data_transfer);

    // The next enumeration carries no old byte in either direction.
    hs_enumerate(&dev, &probe);
    const serial = probe.serial().?;
    try std.testing.expectEqual(t.Phase.initial, serial.session().phase);
    try std.testing.expect(serial.session().tx_idle);
    hs_setup(&dev, &probe, t.line_state(true));
    try std.testing.expect(dev.interface.live());
    try std.testing.expectEqual(t.Phase.open, serial.session().phase);
    hs_out(&dev, &probe, out_ep, "new");
    var rx: [64]u8 = undefined;
    var n = serial.read(&rx);
    n += serial.read(rx[n..]);
    try std.testing.expectEqualStrings("new", rx[0..n]);
    try std.testing.expectEqual(5, serial.write("fresh"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(5, EP_Regs[in_ep].UEP_T_LEN.raw);
    try std.testing.expectEqualStrings("fresh", dev.st(@fromBackingInt(in_ep), .in).buf[0..5]);
    try std.testing.expectEqual(TOG_DATA0, EP_Regs[in_ep].UEP_TX_CTRL.read().TOG);
}

test "USBHS detach exits every SETUP route without a TRANSFER release or OUT restore" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{ .retire_in_place = false });
    inline for (.{ .setup_act, .setup_act_with_bulk, .transfer_setup }) |route| {
        var dev: Device = undefined;
        test_poll_regs.USB_INT_FG = .{};
        dev.init();
        var probe: t.Probe = .{};
        hs_enumerate(&dev, &probe);
        hs_setup(&dev, &probe, t.line_state(true));
        const in_ep = probe.bulk().in;

        @memcpy(dev.st(.ep0, .out).buf[0..8], std.mem.asBytes(&t.line_state(false)));
        switch (route) {
            .setup_act => test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1,
            .setup_act_with_bulk => {
                // The host took the armed IN as the SETUP arrived.
                try std.testing.expectEqual(3, probe.serial().?.write("old"));
                try std.testing.expect(probe.serial().?.flush());
                test_transfer(TOKEN_IN, in_ep);
                test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
            },
            .transfer_setup => test_transfer(TOKEN_SETUP, 0),
            else => comptime unreachable,
        }
        hs_sentinel_pool = &dev.pool;
        probe.after_setup = hs_sentinel_arm;
        const buffers = probe.buffers;
        dev.poll(false, &probe);
        probe.after_setup = null;
        try hs_sentinel_check();
        try std.testing.expectEqual(buffers, probe.buffers);
        try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
        try std.testing.expectEqual(0, test_poll_regs.USB_CTRL.read().RB_UC_DEV_PU_EN);
    }
}

fn hs_latch_reset() void {
    test_poll_regs.USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
}

test "USBHS reset latched during a completion callback exits the poll and is consumed first" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    var probe: t.Probe = .{};
    hs_enumerate(&dev, &probe);
    hs_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    // A full packet leaves its terminating ZLP to the completion callback.
    try std.testing.expectEqual(64, serial.write(&@as([64]u8, @splat('x'))));
    probe.before_buffer = hs_latch_reset;
    test_transfer(TOKEN_IN, in_ep);
    dev.poll(false, &probe);
    probe.before_buffer = null;
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
    // The ZLP was not armed and the poll left TRANSFER for the reset branch.
    try std.testing.expectEqual(RES_NAK, EP_Regs[in_ep].UEP_TX_CTRL.read().RES);
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);
    try std.testing.expectEqual(1, test_poll_regs.USB_INT_FG.pending.RB_UIF_TRANSFER);

    const buffers = probe.buffers;
    const resets = probe.resets;
    dev.poll(false, &probe);
    try std.testing.expectEqual(resets + 1, probe.resets);
    try std.testing.expectEqual(buffers, probe.buffers);
    try std.testing.expectEqual(TestFlags{ .RB_UIF_SETUP_ACT = 0 }, test_poll_regs.USB_INT_FG.pending);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(probe.serial() == null);
}

test "USBHS refusal on an open idle data IN endpoint stops the function before returning" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    var probe: t.Probe = .{};
    hs_enumerate(&dev, &probe);
    hs_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    // A HAL that still marks the endpoint busy while the class submits to it idle.
    dev.st(@fromBackingInt(in_ep), .in).tx_busy = true;
    usb_detach.test_now_us = 1000;
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
    try std.testing.expectEqual(0, test_poll_regs.USB_CTRL.raw);
    try std.testing.expectEqual(0, test_poll_regs.USB_INT_EN.raw);

    // After the hold the fresh attachment retires the old configuration in core first.
    const resets = probe.resets;
    usb_detach.test_now_us = 1000 + usb_detach.min_hold_us + 1;
    dev.poll(false, &probe);
    try std.testing.expectEqual(resets + 1, probe.resets);
    try std.testing.expect(probe.serial() == null);
    try std.testing.expect(dev.interface.live());
    hs_enumerate(&dev, &probe);
    try std.testing.expectEqual(t.Phase.initial, probe.serial().?.session().phase);
}

test "USBHS detach releases the SIE after its reset and keeps the pull-up off for the hold" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{ .retire_in_place = false });
    var dev: Device = undefined;
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    var probe: t.Probe = .{};
    hs_enumerate(&dev, &probe);
    hs_setup(&dev, &probe, t.line_state(true));

    usb_detach.test_now_us = 1000;
    hs_setup_only(&dev, &probe, t.line_state(false));
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    // RST_SIE is cleared again, so PB6/PB7 are back in USBIO mode (RM V2.2 §22.2.1.1):
    // held, it keeps a full-speed bus in J and the host sees no disconnect. DMA, the
    // pull-up and CLR_ALL are off as well.
    try std.testing.expectEqual(0, test_poll_regs.USB_CTRL.raw);
    try std.testing.expectEqual(0, test_poll_regs.USB_INT_EN.raw);

    // The released SIE does not shorten the hold.
    usb_detach.test_now_us = 1000 + usb_detach.min_hold_us;
    dev.poll(false, &probe);
    try std.testing.expect(dev.detached != null);
    try std.testing.expectEqual(0, test_poll_regs.USB_CTRL.raw);

    usb_detach.test_now_us += 1;
    dev.poll(false, &probe);
    try std.testing.expect(dev.detached == null);
    const fresh = test_poll_regs.USB_CTRL.read();
    try std.testing.expectEqual(0, fresh.RB_UC_RST_SIE);
    try std.testing.expectEqual(1, fresh.RB_UC_DEV_PU_EN);
    try std.testing.expect(dev.interface.live());
}

test "USBHS data submission that finds a reset latched revokes the configuration without arming" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    var probe: t.Probe = .{};
    hs_enumerate(&dev, &probe);
    hs_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    hs_latch_reset();
    EP_Regs[in_ep].UEP_T_LEN.raw = 0x7ff;
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(RES_NAK, EP_Regs[in_ep].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(0x7ff, EP_Regs[in_ep].UEP_T_LEN.raw);
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);

    dev.poll(false, &probe);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(probe.serial() == null);
}

// ---- In-place session retirement ("WCH retirement without a fence") ----

/// The default configuration, which selects in-place retirement on USBHS.
const InPlaceDevice = Polled(.{}, .{});

test "USBHS selects in-place retirement by default" {
    try std.testing.expect(in_place_retirement);
}

/// A fresh in-place device, enumerated, with the CDC session opened by a rise from
/// Initial, which calls no hook.
fn hs_open_in_place(dev: *InPlaceDevice, probe: anytype) !void {
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    hs_enumerate(dev, probe);
    hs_setup(dev, probe, usb_detach.testing.line_state(true));
    try std.testing.expectEqual(usb_detach.testing.Phase.open, probe.serial().?.session().phase);
}

/// The data endpoints' transmit lengths, which only an IN arm writes.
fn hs_data_t_lens() [15]u16 {
    var lens: [15]u16 = undefined;
    for (&lens, 1..) |*len, ep| len.* = EP_Regs[ep].UEP_T_LEN.raw;
    return lens;
}

fn hs_expect_attached(dev: anytype) !void {
    const ctrl = test_poll_regs.USB_CTRL.read();
    try std.testing.expectEqual(0, ctrl.RB_UC_RST_SIE);
    try std.testing.expectEqual(1, ctrl.RB_UC_DEV_PU_EN);
    try std.testing.expect(dev.detached == null);
    try std.testing.expect(dev.interface.live());
}

fn hs_expect_stopped(dev: anytype) !void {
    // SIE reset and released, with DMA, CLR_ALL and the pull-up off (`stop`).
    try std.testing.expectEqual(0, test_poll_regs.USB_CTRL.raw);
    try std.testing.expectEqual(0, test_poll_regs.USB_INT_EN.raw);
    try std.testing.expect(dev.detached != null);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
}

/// The SIE accepts an OUT packet on an armed bulk listen: the data lands in its buffer
/// and the automatic toggle advances (RM v2.5 §22.2.2.10). Nothing is latched.
fn hs_accept_out(dev: anytype, ep: u4, data: []const u8) void {
    const rx = EP_Regs[ep].UEP_RX_CTRL.read();
    @memcpy(dev.st(@fromBackingInt(ep), .out).buf[0..data.len], data);
    set_rx_ctrl(ep, rx.RES, toggle_next(rx.TOG), true);
    Regs.USB_RX_LEN.raw = @intCast(data.len);
    Regs.USB_INT_ST.raw = 1; // TOG_OK
}

/// SET_LINE_CODING at `bit_rate` through `poll`: SETUP, data packet and status IN.
fn hs_set_bit_rate(dev: anytype, probe: anytype, bit_rate: u32) !void {
    hs_setup_only(dev, probe, @bitCast(hs_set_line_coding));
    var coding = hs_line_coding;
    std.mem.writeInt(u32, coding[0..4], bit_rate, .little);
    @memcpy(dev.st(.ep0, .out).buf[0..coding.len], &coding);
    Regs.USB_RX_LEN.raw = coding.len;
    Regs.USB_INT_ST.raw = 1; // TOG_OK
    test_transfer(TOKEN_OUT, 0);
    dev.poll(false, probe);
    Regs.USB_INT_ST.raw = 0;
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, probe);
    try std.testing.expectEqual(bit_rate, probe.serial().?.line_coding.bit_rate.native());
}

/// `setup_data_transfer` as the SETUP callback left it, before the poll's exit resets it.
var hs_in_place_dev: ?*InPlaceDevice = null;
var hs_transfer_seen: @FieldType(InPlaceDevice, "setup_data_transfer") = .inactive;

fn hs_record_transfer() void {
    hs_transfer_seen = hs_in_place_dev.?.setup_data_transfer;
}

test "USBHS in place: an idle DTR fall writes no endpoint and keeps the bus" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try hs_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const out_ep = probe.bulk().out;
    const open = serial.session().generation;
    try std.testing.expect(dev.st(@fromBackingInt(out_ep), .out).rx_armed);
    const rx_before = EP_Regs[out_ep].UEP_RX_CTRL.read();
    const tx_before = EP_Regs[probe.bulk().in].UEP_TX_CTRL.read();
    const lens = hs_data_t_lens();

    test_data_ctrl_writes = 0;
    hs_setup(&dev, &probe, t.line_state(false));
    try std.testing.expectEqual(0, test_data_ctrl_writes);
    try std.testing.expectEqual(lens, hs_data_t_lens());
    try std.testing.expectEqual(rx_before, EP_Regs[out_ep].UEP_RX_CTRL.read());
    try std.testing.expectEqual(tx_before, EP_Regs[probe.bulk().in].UEP_TX_CTRL.read());
    try hs_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.closed, serial.session().phase);
    try std.testing.expect(serial.session().generation != open);
    try std.testing.expect(serial.session().tx_idle);
}

test "USBHS in place: a DTR fall with IN armed, ZLP armed or taken with its TRANSFER latched detaches" {
    const t = usb_detach.testing;
    for ([_]enum { data, zlp, taken }{ .data, .zlp, .taken }) |case| {
        var dev: InPlaceDevice = undefined;
        var probe: t.Probe = .{};
        try hs_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const in_ep = probe.bulk().in;
        if (case == .zlp) {
            // A full packet the host took: its completion arms the terminating ZLP.
            try std.testing.expectEqual(64, serial.write(&@as([64]u8, @splat('x'))));
            test_transfer(TOKEN_IN, in_ep);
            dev.poll(false, &probe);
            try std.testing.expectEqual(0, EP_Regs[in_ep].UEP_T_LEN.raw);
        } else {
            try std.testing.expectEqual(3, serial.write("old"));
            try std.testing.expect(serial.flush());
        }
        try std.testing.expect(dev.st(@fromBackingInt(in_ep), .in).tx_busy);
        try std.testing.expectEqual(RES_ACK, EP_Regs[in_ep].UEP_TX_CTRL.read().RES);
        // The host took the packet as the SETUP arrived: its TRANSFER is co-latched.
        if (case == .taken) test_transfer(TOKEN_IN, in_ep);

        usb_detach.test_now_us = 1000;
        const buffers = probe.buffers;
        hs_setup_only(&dev, &probe, t.line_state(false));
        try hs_expect_stopped(&dev);
        try std.testing.expect(probe.serial() == null);

        // The old packet's completion is never served.
        test_transfer(TOKEN_IN, in_ep);
        dev.poll(false, &probe);
        usb_detach.test_now_us = 1000 + usb_detach.min_hold_us + 1;
        dev.poll(false, &probe);
        try std.testing.expectEqual(buffers, probe.buffers);
        try std.testing.expect(dev.interface.live());
    }
}

test "USBHS in place: a DTR fall with a reported data or ZLP OUT unread rearms it at the same toggle" {
    const t = usb_detach.testing;
    for ([_][]const u8{ "old out", "" }) |old| {
        var dev: InPlaceDevice = undefined;
        var probe: t.Probe = .{};
        try hs_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const out_ep = probe.bulk().out;
        hs_out(&dev, &probe, out_ep, old);
        const reported = EP_Regs[out_ep].UEP_RX_CTRL.read();
        try std.testing.expectEqual(RES_NAK, reported.RES);
        try std.testing.expect(!dev.st(@fromBackingInt(out_ep), .out).rx_armed);

        test_data_ctrl_writes = 0;
        hs_setup(&dev, &probe, t.line_state(false));
        try hs_expect_attached(&dev);
        try std.testing.expectEqual(t.Phase.closed, serial.session().phase);
        // One listen, at the toggle the reported packet left, with its armed toggle.
        try std.testing.expectEqual(1, test_data_ctrl_writes);
        const armed = EP_Regs[out_ep].UEP_RX_CTRL.read();
        try std.testing.expectEqual(RES_ACK, armed.RES);
        try std.testing.expectEqual(reported.TOG, armed.TOG);
        try std.testing.expect(armed.AUTO);
        const st_out = dev.st(@fromBackingInt(out_ep), .out);
        try std.testing.expect(st_out.rx_armed);
        try std.testing.expectEqual(armed.TOG, st_out.rx_armed_toggle);
        try std.testing.expectEqual(0, st_out.rx_last_len);

        // A later OUT in Closed is drained, and the endpoint listens again.
        const buffers = probe.buffers;
        hs_out(&dev, &probe, out_ep, "late");
        try std.testing.expectEqual(buffers + 1, probe.buffers);
        try std.testing.expectEqual(RES_ACK, EP_Regs[out_ep].UEP_RX_CTRL.read().RES);

        hs_setup(&dev, &probe, t.line_state(true));
        try hs_expect_attached(&dev);
        hs_out(&dev, &probe, out_ep, "new");
        var rx: [64]u8 = undefined;
        var n = serial.read(&rx);
        n += serial.read(rx[n..]);
        try std.testing.expectEqualStrings("new", rx[0..n]);
    }
}

test "USBHS in place: a rise from Closed scrubs an old OUT under its held TRANSFER and delivers the next once" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try hs_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const out_ep = probe.bulk().out;
    hs_setup(&dev, &probe, t.line_state(false));

    // The old OUT was accepted, and its TRANSFER is co-latched with the rise's SETUP_ACT
    // with INT_ST naming it.
    hs_accept_out(&dev, out_ep, "old");
    const advanced = EP_Regs[out_ep].UEP_RX_CTRL.read().TOG;
    test_transfer(TOKEN_OUT, out_ep);
    const buffers = probe.buffers;
    hs_in_place_dev = &dev;
    probe.after_setup = hs_record_transfer;
    hs_setup(&dev, &probe, t.line_state(true));
    probe.after_setup = null;
    try std.testing.expectEqual(.retire, hs_transfer_seen);
    try hs_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.open, serial.session().phase);
    try std.testing.expectEqual(buffers, probe.buffers);
    try std.testing.expectEqual(0, test_poll_regs.USB_INT_FG.pending.RB_UIF_TRANSFER);
    const scrubbed = EP_Regs[out_ep].UEP_RX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, scrubbed.RES);
    try std.testing.expectEqual(advanced, scrubbed.TOG);
    try std.testing.expect(scrubbed.AUTO);
    try std.testing.expectEqual(advanced, dev.st(@fromBackingInt(out_ep), .out).rx_armed_toggle);
    try std.testing.expectEqual(0, serial.available());

    hs_out(&dev, &probe, out_ep, "new");
    try std.testing.expectEqual(buffers + 1, probe.buffers);
    var rx: [64]u8 = undefined;
    var n = serial.read(&rx);
    n += serial.read(rx[n..]);
    try std.testing.expectEqualStrings("new", rx[0..n]);
    try std.testing.expectEqual(0, serial.read(&rx));
}

test "USBHS in place: the OUT call reads the reset latch after a scrub's write" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try hs_open_in_place(&dev, &probe);
    const out_ep = probe.bulk().out;
    hs_setup(&dev, &probe, t.line_state(false));

    // An old OUT accepted, its TRANSFER held through a SETUP dispatch with INT_ST naming
    // it: the OUT call scrubs it.
    hs_accept_out(&dev, out_ep, "old");
    const advanced = EP_Regs[out_ep].UEP_RX_CTRL.read().TOG;
    test_transfer(TOKEN_OUT, out_ep);
    dev.setup_data_transfer = .watching;

    // Reads of INT_FG: the entry read, `held_data_transfer`'s, then the read after the
    // write. The reset latches before the last, which alone can see it.
    test_poll_regs.USB_INT_FG.before_read = .{ .nth = 3, .action = hs_latch_reset };
    test_data_ctrl_writes = 0;
    try std.testing.expectError(error.Unavailable, dev.interface.ep_retire(.out(@fromBackingInt(out_ep)), 512));
    try std.testing.expect(test_poll_regs.USB_INT_FG.before_read == null);
    try std.testing.expectEqual(1, test_data_ctrl_writes);
    const scrubbed = EP_Regs[out_ep].UEP_RX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, scrubbed.RES);
    try std.testing.expectEqual(advanced, scrubbed.TOG);
    try std.testing.expectEqual(.retire, dev.setup_data_transfer);
    try std.testing.expect(dev.detached == null);
}

/// Opens a session and, for `rise`, closes it in place, then moves the CDC bulk OUT's
/// toggle as an accepted packet does, leaving its listen armed.
fn hs_moved_toggle(dev: *InPlaceDevice, probe: anytype, rise: bool) !u4 {
    try hs_open_in_place(dev, probe);
    if (rise) hs_setup(dev, probe, usb_detach.testing.line_state(false));
    try hs_expect_attached(dev);
    const out_ep = probe.bulk().out;
    hs_accept_out(dev, out_ep, "old");
    return out_ep;
}

test "USBHS in place: a moved toggle at a SETUP reported through TRANSFER trips the detach" {
    const t = usb_detach.testing;
    for ([_]bool{ false, true }) |rise| {
        var dev: InPlaceDevice = undefined;
        var probe: t.Probe = .{};
        const out_ep = try hs_moved_toggle(&dev, &probe, rise);
        const moved = EP_Regs[out_ep].UEP_RX_CTRL.read();

        @memcpy(dev.st(.ep0, .out).buf[0..8], std.mem.asBytes(&t.line_state(rise)));
        test_transfer(TOKEN_SETUP, 0);
        test_data_ctrl_writes = 0;
        usb_detach.test_now_us = 1000;
        dev.poll(false, &probe);
        try hs_expect_stopped(&dev);
        try std.testing.expectEqual(0, test_data_ctrl_writes);
        try std.testing.expectEqual(moved, EP_Regs[out_ep].UEP_RX_CTRL.read());
    }
}

test "USBHS in place: a moved toggle under a TRANSFER that INT_ST gives another endpoint trips the detach" {
    const t = usb_detach.testing;
    const Other = enum { ep0, notification_in, second_out };
    for ([_]Other{ .ep0, .notification_in, .second_out }) |other| {
        var dev: InPlaceDevice = undefined;
        test_poll_regs.USB_INT_FG = .{};
        dev.init();
        var probe: t.TwoProbe = .{};
        hs_enumerate(&dev, &probe);
        const a = t.bulk_of(probe.function("serial").?);
        const b = t.bulk_of(probe.function("second").?);
        hs_setup(&dev, &probe, t.line_state_at(a.interface, true));
        hs_accept_out(&dev, a.out, "old");
        const moved = EP_Regs[a.out].UEP_RX_CTRL.read();
        switch (other) {
            .ep0 => test_transfer(TOKEN_OUT, 0),
            .notification_in => test_transfer(TOKEN_IN, a.notifi),
            .second_out => test_transfer(TOKEN_OUT, b.out),
        }

        hs_in_place_dev = &dev;
        hs_transfer_seen = .inactive;
        probe.after_setup = hs_record_transfer;
        test_data_ctrl_writes = 0;
        usb_detach.test_now_us = 1000;
        hs_setup_only(&dev, &probe, t.line_state_at(a.interface, false));
        probe.after_setup = null;
        try hs_expect_stopped(&dev);
        try std.testing.expectEqual(.watching, hs_transfer_seen);
        try std.testing.expectEqual(0, test_data_ctrl_writes);
        try std.testing.expectEqual(moved, EP_Regs[a.out].UEP_RX_CTRL.read());
    }
}

var hs_scramble_buf: []u8 = &.{};

fn hs_scramble_ep0() void {
    hs_scramble_buf[0] ^= 0xff;
}

test "USBHS in place: a moved toggle whose TRANSFER an earlier poll released as EP0's trips the detach" {
    const t = usb_detach.testing;
    for ([_]bool{ false, true }) |rise| {
        var dev: InPlaceDevice = undefined;
        var probe: t.Probe = .{};
        const out_ep = try hs_moved_toggle(&dev, &probe, rise);
        const moved = EP_Regs[out_ep].UEP_RX_CTRL.read();

        // SETUP_ACT co-latched with the OUT's TRANSFER while INT_ST names EP0, and the
        // SETUP's copies differ: the poll drops it and releases the TRANSFER unserved.
        const setups = probe.setups;
        @memcpy(dev.st(.ep0, .out).buf[0..8], std.mem.asBytes(&t.line_state(rise)));
        hs_scramble_buf = dev.st(.ep0, .out).buf;
        test_poll_regs.before_sample = .{ .nth = 2, .action = hs_scramble_ep0 };
        test_transfer(TOKEN_SETUP, 0);
        test_poll_regs.USB_INT_FG.pending.RB_UIF_SETUP_ACT = 1;
        dev.poll(false, &probe);
        try std.testing.expectEqual(setups, probe.setups);
        try std.testing.expectEqual(0, test_poll_regs.USB_INT_FG.pending.RB_UIF_TRANSFER);

        // The edge then comes on a standalone SETUP_ACT with no TRANSFER held.
        hs_in_place_dev = &dev;
        hs_transfer_seen = .inactive;
        probe.after_setup = hs_record_transfer;
        test_data_ctrl_writes = 0;
        usb_detach.test_now_us = 1000;
        hs_setup_only(&dev, &probe, t.line_state(rise));
        probe.after_setup = null;
        try std.testing.expectEqual(setups + 1, probe.setups);
        try hs_expect_stopped(&dev);
        try std.testing.expectEqual(.watching, hs_transfer_seen);
        try std.testing.expectEqual(0, test_data_ctrl_writes);
        try std.testing.expectEqual(moved, EP_Regs[out_ep].UEP_RX_CTRL.read());
    }
}

/// The read of INT_FG, counted from the edge's SETUP callback, before which a bus reset
/// latches.
var hs_reset_read: u32 = 0;

fn hs_arm_reset_read() void {
    test_poll_regs.USB_INT_FG.before_read = .{ .nth = hs_reset_read, .action = hs_latch_reset };
}

test "USBHS in place: a bus reset at either retirement returns Unavailable and writes nothing after it" {
    const t = usb_detach.testing;
    const Case = struct {
        /// The reported OUT the fall finds unread, which makes the OUT call arm.
        reported_out: bool,
        /// Reads of INT_FG from the SETUP callback: core's currentness check, then the
        /// OUT call's entry read, the read after its arm when it arms, and the IN call's.
        nth: u32,
        writes: u32,
    };
    for ([_]Case{
        .{ .reported_out = false, .nth = 2, .writes = 0 }, // OUT entry
        .{ .reported_out = true, .nth = 3, .writes = 1 }, // after the OUT arm
        .{ .reported_out = false, .nth = 3, .writes = 0 }, // IN entry
    }) |case| {
        var dev: InPlaceDevice = undefined;
        var probe: t.Probe = .{};
        try hs_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const in_ep = probe.bulk().in;
        if (case.reported_out) hs_out(&dev, &probe, probe.bulk().out, "old");
        const tx_before = EP_Regs[in_ep].UEP_TX_CTRL.read();

        hs_reset_read = case.nth;
        probe.before_setup = hs_arm_reset_read;
        test_data_ctrl_writes = 0;
        hs_setup_only(&dev, &probe, t.line_state(false));
        probe.before_setup = null;
        try std.testing.expect(test_poll_regs.USB_INT_FG.before_read == null);
        try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
        try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
        try std.testing.expectEqual(case.writes, test_data_ctrl_writes);
        try std.testing.expectEqual(tx_before, EP_Regs[in_ep].UEP_TX_CTRL.read());
        try std.testing.expect(dev.detached == null);

        const resets = probe.resets;
        dev.poll(false, &probe);
        try std.testing.expectEqual(resets + 1, probe.resets);
        try std.testing.expect(probe.serial() == null);
        try hs_expect_attached(&dev);
    }

    // The OUT call reads the latch after its arm, not only the IN call after it.
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try hs_open_in_place(&dev, &probe);
    const out_ep = probe.bulk().out;
    hs_out(&dev, &probe, out_ep, "old");
    test_poll_regs.USB_INT_FG.before_read = .{ .nth = 2, .action = hs_latch_reset };
    try std.testing.expectError(error.Unavailable, dev.interface.ep_retire(.out(@fromBackingInt(out_ep)), 512));
    try std.testing.expectEqual(RES_ACK, EP_Regs[out_ep].UEP_RX_CTRL.read().RES);
}

test "USBHS in place: a rise from Closed after writes while Closed does not detach" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try hs_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;
    hs_setup(&dev, &probe, t.line_state(false));
    try std.testing.expectEqual(7, serial.write("dropped"));
    try std.testing.expect(serial.flush());
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);

    hs_setup(&dev, &probe, t.line_state(true));
    try hs_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.open, serial.session().phase);
    try std.testing.expectEqual(5, serial.write("fresh"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqualStrings("fresh", dev.st(@fromBackingInt(in_ep), .in).buf[0..5]);
}

test "USBHS without the in-place selection detaches at the first retirement of an idle fall" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{ .retire_in_place = false });
    var dev: Device = undefined;
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    var probe: t.Probe = .{};
    hs_enumerate(&dev, &probe);
    hs_setup(&dev, &probe, t.line_state(true));
    const out_ep = probe.bulk().out;
    const rx_before = EP_Regs[out_ep].UEP_RX_CTRL.read();

    test_data_ctrl_writes = 0;
    hs_setup_only(&dev, &probe, t.line_state(false));
    try hs_expect_stopped(&dev);
    try std.testing.expectEqual(0, test_data_ctrl_writes);
    try std.testing.expectEqual(rx_before, EP_Regs[out_ep].UEP_RX_CTRL.read());
}

test "USBHS in place: a fall of one CDC function leaves the other's armed IN untouched" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    test_poll_regs.USB_INT_FG = .{};
    dev.init();
    var probe: t.TwoProbe = .{};
    hs_enumerate(&dev, &probe);
    const a = t.bulk_of(probe.function("serial").?);
    const b = t.bulk_of(probe.function("second").?);
    hs_setup(&dev, &probe, t.line_state_at(a.interface, true));
    hs_setup(&dev, &probe, t.line_state_at(b.interface, true));
    const second = probe.function("second").?;
    try std.testing.expectEqual(3, second.write("B's"));
    try std.testing.expect(second.flush());
    const b_tx = EP_Regs[b.in].UEP_TX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, b_tx.RES);

    test_data_ctrl_writes = 0;
    hs_setup(&dev, &probe, t.line_state_at(a.interface, false));
    try hs_expect_attached(&dev);
    try std.testing.expectEqual(0, test_data_ctrl_writes);
    try std.testing.expectEqual(t.Phase.closed, probe.function("serial").?.session().phase);
    try std.testing.expectEqual(t.Phase.open, second.session().phase);
    try std.testing.expectEqual(b_tx, EP_Regs[b.in].UEP_TX_CTRL.read());
    try std.testing.expectEqual(3, EP_Regs[b.in].UEP_T_LEN.raw);
    try std.testing.expect(dev.st(@fromBackingInt(b.in), .in).tx_busy);
}

test "USBHS in place: a touch closed in place and a close with output in flight are both counted" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try hs_open_in_place(&dev, &probe);
    try hs_set_bit_rate(&dev, &probe, usb.drivers.CDC.touch_bit_rate);

    hs_setup(&dev, &probe, t.line_state(false));
    try hs_expect_attached(&dev);
    const serial = probe.serial().?;
    try std.testing.expectEqual(usb.drivers.CDC.Closes{ .count = 1, .touches = 1 }, serial.closes());

    hs_setup(&dev, &probe, t.line_state(true));
    try std.testing.expectEqual(3, serial.write("out"));
    try std.testing.expect(serial.flush());
    usb_detach.test_now_us = 1000;
    hs_setup_only(&dev, &probe, t.line_state(false));
    try hs_expect_stopped(&dev);

    usb_detach.test_now_us = 1000 + usb_detach.min_hold_us + 1;
    dev.poll(false, &probe);
    hs_enumerate(&dev, &probe);
    try std.testing.expectEqual(usb.drivers.CDC.Closes{ .count = 2, .touches = 2 }, probe.serial().?.closes());
}
