//! WCH USBFS/OTG device backend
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
pub const USB_MAX_ENDPOINTS_COUNT = 8;

const max_buffer_pool_size = USB_MAX_ENDPOINTS_COUNT * 2 * 64 + 64;

/// Physical-layer USB setup (placeholder for API compatibility with USBD).
/// USBFS pins are fixed by the peripheral and not configurable.
pub const Setup = struct {};

pub const Config = struct {
    max_endpoints_count: comptime_int = USB_MAX_ENDPOINTS_COUNT,

    // setting this to true is a compile error for the USBFS peripheral
    // Here for compatibility with the HS peripheral
    prefer_high_speed: bool = false,

    /// Static buffer pool in SRAM, bump-allocated.
    buffer_bytes: comptime_int = max_buffer_pool_size,

    /// Whether `ep_retire` retires a CDC session in place where it can, instead of
    /// stopping the function at every call. Defaults to `in_place_retirement`.
    retire_in_place: bool = in_place_retirement,
};

/// Whether USBFS's in-place session retirement is selected by default on this chip:
/// `retires_in_place_by_default` for the chip the image is built for.
pub const in_place_retirement = retires_in_place_by_default(@import("variant").chip);

/// Whether USBFS on `chip` selects in-place session retirement by default. Hardware
/// tests H21 and H22 pass on CH32V30x USBFS; they have not run on CH32V20x, which keeps
/// the stop at every fall ("WCH retirement without a fence" in docs/design/usb-device.md).
pub fn retires_in_place_by_default(comptime chip: @TypeOf(@import("variant").chip)) bool {
    return switch (chip) {
        .v30x, .v30x_d8c, .v307 => true,
        .v203_d6, .v203_d8, .v208 => false,
        .legacy => @compileError("USBFS is driven on CH32V20x and CH32V30x only"),
    };
}

const Regs = peripherals.USB_OTG_FS;

// The host model implements write-one-to-clear semantics for the poll flags.
const PollRegs = if (@import("builtin").is_test) &test_poll_regs else Regs;
const TestFlags = packed struct(u8) {
    RB_UIF_BUS_RST__RB_UIF_DETECT: u1 = 0,
    RB_UIF_TRANSFER: u1 = 0,
    RB_UIF_SUSPEND: u1 = 0,
    RB_UIF_HST_SOF: u1 = 0,
    RB_UIF_FIFO_OV: u1 = 0,
    reserved: u3 = 0,
};
const TestStatus = packed struct(u8) {
    MASK_UIS_H_RES__MASK_UIS_ENDP: u4 = 0,
    MASK_UIS_TOKEN: u2 = 0,
    reserved: u2 = 0,
};
var test_poll_regs: struct {
    R8_USB_CTRL: microzig.mmio.Mmio(packed struct(u8) {
        RB_UC_DMA_EN: u1 = 0,
        RB_UC_CLR_ALL: u1 = 0,
        RB_UC_RST_SIE: u1 = 0,
        RB_UC_INT_BUSY: u1 = 0,
        MASK_UC_SYS_CTRL_RB_UC_DEV_PU_EN: u2 = 0,
        RB_UC_LOW_SPEED: u1 = 0,
        RB_UC_HOST_MODE: u1 = 0,
    }) = .{ .raw = 0 },
    UDEV_CTRL__UHOST_CTRL: microzig.mmio.Mmio(packed struct(u8) {
        RB_UH_PORT_EN__RB_UD_PORT_EN: u1 = 0,
        RB_UH_BUS_RESET__RB_UD_GP_BIT: u1 = 0,
        RB_UH_LOW_SPEED__RB_UD_LOW_SPEED: u1 = 0,
        reserved: u1 = 0,
        RB_UH_DM_PIN__RB_UD_DM_PIN: u1 = 0,
        RB_UH_DP_PIN__RB_UD_DP_PIN: u1 = 0,
        reserved2: u1 = 0,
        RB_UH_PD_DIS__RB_UD_PD_DIS: u1 = 0,
    }) = .{ .raw = 0 },
    R8_USB_INT_EN: microzig.mmio.Mmio(packed struct(u8) {
        RB_UIE_BUS_RST__RB_UIE_DETECT: u1 = 0,
        RB_UIE_TRANSFER: u1 = 0,
        RB_UIE_SUSPEND: u1 = 0,
        RB_UIE_HST_SOF: u1 = 0,
        RB_UIE_FIFO_OV: u1 = 0,
        reserved: u1 = 0,
        RB_UIE_DEV_NAK: u1 = 0,
        RB_UIE_DEV_SOF: u1 = 0,
    }) = .{ .raw = 0 },
    R8_USB_INT_FG: struct {
        pending: TestFlags = .{},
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
            return self.pending;
        }

        fn write(self: *@This(), clear: TestFlags) void {
            self.pending = @bitCast(@as(u8, @bitCast(self.pending)) & ~@as(u8, @bitCast(clear)));
        }
    } = .{},
    R8_USB_INT_ST: microzig.mmio.Mmio(TestStatus) = .{ .raw = 0 },
    R8_USB_DEV_AD: microzig.mmio.Mmio(packed struct(u8) {
        MASK_USB_ADDR: u7 = 0,
        reserved: u1 = 0,
    }) = .{ .raw = 0 },
    dma: [8]Reg_U32 = @splat(.{ .raw = 0 }),
    R8_UEP4_1_MOD: Reg_U8 = .{ .raw = 0 },
    R8_UEP2_3_MOD__R8_UH_EP_MOD: Reg_U8 = .{ .raw = 0 },
    R8_UEP5_6_MOD: Reg_U8 = .{ .raw = 0 },
    R8_UEP7_MOD: Reg_U8 = .{ .raw = 0 },
    /// Runs just before the `nth` sample of the EP0 buffer (counted from the arming): a
    /// DMA write or a latch the test places between the HAL's reads.
    before_sample: ?struct { nth: u32 = 1, action: *const fn () void } = null,

    fn sample(self: *@This()) void {
        if (self.before_sample) |*hook| {
            hook.nth -= 1;
            if (hook.nth != 0) return;
            const action = hook.action;
            self.before_sample = null;
            action();
        }
    }
} = .{};

const EP_State = struct {
    buf: []align(4) u8 = &[_]u8{},
    // OUT:
    rx_armed: bool = false,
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
// --- USBHD token encodings ---
const TOKEN_OUT: u2 = 0;
const TOKEN_SOF: u2 = 1;
const TOKEN_IN: u2 = 2;
const TOKEN_SETUP: u2 = 3;

// --- endpoint response encodings ---
const RES_ACK: u2 = 0;
const RES_NAK: u2 = 2;
const RES_STALL: u2 = 3;

const TOG_DATA0: u1 = 0;
const TOG_DATA1: u1 = 1;

fn toggle_next(tog: u1) u1 {
    return if (tog == TOG_DATA0) TOG_DATA1 else TOG_DATA0;
}

// We use offset-based access for per-EP regs to keep helpers compact.
const Reg_U32 = microzig.mmio.Mmio(packed struct(u32) { v: u32 = 0 });
const Reg_U16 = microzig.mmio.Mmio(packed struct(u16) { v: u16 = 0 });
const Reg_U8 = microzig.mmio.Mmio(packed struct(u8) { v: u8 = 0 });
pub const RegCtrl = microzig.mmio.Mmio(packed struct(u8) {
    /// bit mask of handshake response type for USB endpoint X receiving (OUT)
    RES: u2 = 0x0,
    /// expected data toggle flag of USB endpoint X receiving (OUT): 0=DATA0, 1=DATA1
    TOG: u1 = 0x0,
    /// enable automatic toggle after successful transfer completion on endpoint 1/2/3: 0=manual toggle, 1=automatic toggle
    AUTO: bool = false,
    padding: u4 = 0,
});

// Endpoint DMA: 0x10 + ep*4 (EP0..EP7)
// Depending on mode, DMA buffers must have at least 128
// or 256 bytes, and contain the TX and RX buffers
const UEP_DMA: *volatile [8]Reg_U32 = if (@import("builtin").is_test) &test_poll_regs.dma else @ptrFromInt(0x50000010); // Regs.R32_UEP0_DMA
const EP_Regs: *volatile [8]extern struct {
    // CH32FV2x_V3x RM §23.2.2.7: EP3 uses bits 9:0. Use the
    // halfword access used by WCH EVT so reserved upper bits are zero.
    UEP_T_LEN: Reg_U16,
    UEP_TX_CTRL: RegCtrl,
    UEP_RX_CTRL: RegCtrl,
} = if (@import("builtin").is_test) @ptrCast(&microzig.testing_io.fs_ep_regs) else @ptrFromInt(0x50000030); // Regs.R8_UEP0_T_LEN

/// Data endpoint TX_CTRL and RX_CTRL writes, counted by the host tests.
var test_data_ctrl_writes: u32 = 0;

fn set_tx_ctrl(ep: u4, res: u2, tog: u1, auto: bool) void {
    // [1:0]=RES, [2]=TOG, [3]=AUTO
    const tx_ctrl: *volatile RegCtrl = &EP_Regs[ep].UEP_TX_CTRL;
    tx_ctrl.write(.{
        .RES = res,
        .TOG = tog,
        .AUTO = auto,
    });
    if (@import("builtin").is_test and ep != 0) test_data_ctrl_writes += 1;
}
fn set_rx_ctrl(ep: u4, res: u2, tog: u1, auto: bool) void {
    const ctrl: *volatile RegCtrl = &EP_Regs[ep].UEP_RX_CTRL;
    ctrl.write(.{
        .RES = res,
        .TOG = tog,
        .AUTO = auto,
    });
    if (@import("builtin").is_test and ep != 0) test_data_ctrl_writes += 1;
}

fn current_rx_tog(ep: u4) u1 {
    const rx_ctrl: *volatile RegCtrl = &EP_Regs[ep].UEP_RX_CTRL;
    return rx_ctrl.read().TOG;
}
fn current_tx_tog(ep: u4) u1 {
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

fn enable_endpoint(ep: u4) void {
    if (ep == 0) return;

    const mode: *volatile Reg_U8 = switch (ep) {
        1, 4 => @ptrCast(&PollRegs.R8_UEP4_1_MOD),
        2, 3 => @ptrCast(&PollRegs.R8_UEP2_3_MOD__R8_UH_EP_MOD),
        5, 6 => @ptrCast(&PollRegs.R8_UEP5_6_MOD),
        7 => @ptrCast(&PollRegs.R8_UEP7_MOD),
        else => unreachable,
    };
    const enable_bits: u8 = switch (ep) {
        1, 3, 6 => (1 << 6) | (1 << 7),
        2, 4, 5, 7 => (1 << 2) | (1 << 3),
        else => unreachable,
    };
    // With RX and TX enabled and BUF_MOD clear, the hardware uses a
    // contiguous 128-byte buffer: OUT at UEPn_DMA and IN at UEPn_DMA + 64.
    // The unused direction remains disabled at the protocol level by NAK.
    mode.raw |= enable_bits;
}

/// Polled USBFS device backend for the MicroZig core USB controller.
pub fn Polled(comptime _: Setup, comptime cfg: Config) type {
    comptime {
        if (cfg.max_endpoints_count < 1)
            @compileError("USBFS max_endpoints_count must include endpoint 0");
        if (cfg.prefer_high_speed)
            @compileError("USBFS only supports Full Speed, not High Speed");
        if (cfg.max_endpoints_count > USB_MAX_ENDPOINTS_COUNT)
            @compileError("USBFS max_endpoints_count cannot exceed 8");
        if (cfg.buffer_bytes < 128)
            @compileError("USBFS buffer_bytes must be at least 128");
    }

    return struct {
        const Self = @This();

        pub const device_capabilities: usb.DeviceCapabilities = .{
            .max_supported_bcd_usb = .v2_00, // Is this correct?
            .max_packet_size0 = 64,
            .max_packet_size = 64,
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
        /// The SETUP dispatched last still owns EP0: set before its dispatch, cleared
        /// when it is refused, retired or completed, and on reset. Outside it no EP0
        /// response is published ("EP0 stale arms" in docs/design/usb-device.md).
        ep0_owned: bool = false,
        /// `poll` is serving a TRANSFER that INT_BUSY still holds. EP0 responses are
        /// published only inside that hold (CH32FV2x_V3x RM v2.5 §23.2.1.1).
        serving: bool = false,
        /// `ep_writev(.ep0)` copied a reply into the EP0 buffer, which both directions
        /// share, and neither an EP0 IN completion nor the read's status OUT has followed:
        /// a SETUP accepted under the hold may lie under that copy, so the next SETUP's
        /// TRANSFER is dropped (the USBFS reply-copy rule in docs/design/usb-device.md).
        discard_ep0_setup: bool = false,
        /// The DATA PID the next control-write data packet carries: DATA1 after the
        /// SETUP, then alternating per delivered packet (USB 2.0 §8.5.3).
        ep0_rx_pid: u1 = TOG_DATA1,
        /// The length of the armed control-write data listen, until its packet completes.
        ep0_listen: ?u16 = null,
        /// The guarded copy of the current data packet, handed out once by `ep_readv`.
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
        /// before the pull-up is enabled.
        pub fn init(self: *Self) void {
            log.info("USBFS init starting", .{});
            // USBFS cannot withdraw an armed bulk IN, so `ep_retire` can end a session by
            // controlled detach.
            self.interface = .{ .vtable = &vtable, .retire_by_detach = true };
            self.endpoints = @splat(@splat(.{}));
            self.control = .{};
            self.ep0_owned = false;
            self.serving = false;
            self.discard_ep0_setup = false;
            self.reset_ep0_data();
            self.detached = null;
            self.core_stale = false;
            @memset(self.pool[0..64], 0x7e);
            @memset(self.pool[64..], 0);

            self.buffer_pool = @alignCast(self.pool[64..]);

            usbfs_hw_init();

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

            // EP0 is idle at TX/RX NAK: an ordinary OUT is acknowledged only for a
            // request that asked for it. That SETUP is still received with RX NAK is
            // bench check H14 in docs/design/usb-device.md.

            // Enable D+ pull-up to signal device presence to host.
            // Must happen AFTER EP0 is configured.
            PollRegs.R8_USB_CTRL.write(.{
                .RB_UC_DMA_EN = 1,
                .RB_UC_INT_BUSY = 1,
                .MASK_UC_SYS_CTRL_RB_UC_DEV_PU_EN = 0b10, // DEV_PU_EN
            });
        }

        // TODO: replace with fixedbuffer allocator?
        fn endpoint_alloc(self: *Self, size: usize) []align(4) u8 {
            // Checked in every build: past the pool, the endpoint's DMA would write over
            // whatever the linker placed after this device.
            if (self.buffer_pool.len < size) @panic("USBFS buffer_bytes too small for the opened endpoints");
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

            set_tx_ctrl(0, RES_NAK, TOG_DATA0, false);
            set_rx_ctrl(0, RES_NAK, TOG_DATA0, false);
        }

        /// Withdraws both EP0 responses of a request that is no longer current. Its
        /// core state is dropped by the controller's own currentness check.
        fn retire_ep0(self: *Self) void {
            self.control = .{};
            self.ep0_owned = false;
            self.discard_ep0_setup = false;
            self.reset_ep0_data();
            self.st(.ep0, .in).tx_busy = false;
            set_tx_ctrl(0, RES_NAK, current_tx_tog(0), false);
            set_rx_ctrl(0, RES_NAK, current_rx_tog(0), false);
        }

        fn ep0_current(itf: *usb.DeviceInterface) bool {
            const self: *Self = @fieldParentPtr("interface", itf);
            // USBFS has no SETUP flag (RM v2.2 §23.2.1.5): a SETUP accepted under the
            // held TRANSFER writes the EP0 buffer during the hold and is reported only
            // by its own TRANSFER after the W1C (CH32V307 bench). Currentness here is
            // ownership, the hold and no bus reset; what such a SETUP can overwrite is
            // covered by the data-capture guard and the reply-copy rule ("WCH
            // control-write guard" in docs/design/usb-device.md).
            return self.ep0_owned and self.serving and
                PollRegs.R8_USB_INT_FG.read().RB_UIF_BUS_RST__RB_UIF_DETECT == 0;
        }

        fn reset_ep0_data(self: *Self) void {
            self.ep0_rx_pid = TOG_DATA1;
            self.ep0_listen = null;
            self.ep0_rx_len = null;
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
            const flags = PollRegs.R8_USB_INT_FG.read();
            if (flags.RB_UIF_SUSPEND == 0 and flags.RB_UIF_FIFO_OV == 0 and
                flags.RB_UIF_BUS_RST__RB_UIF_DETECT == 0 and flags.RB_UIF_TRANSFER == 0)
                return;

            if (flags.RB_UIF_SUSPEND != 0) {
                PollRegs.R8_USB_INT_FG.write(.{ .RB_UIF_SUSPEND = 1 });
            }

            if (flags.RB_UIF_FIFO_OV != 0) {
                log.warn("FIFO overflow!", .{});
                PollRegs.R8_USB_INT_FG.write(.{ .RB_UIF_FIFO_OV = 1 });
                // An overflow leaves no proof for an EP0 capture in progress: retire
                // the transfer before a co-latched completion can advance it.
                if (self.ep0_owned) self.stall_control();
            }

            if (flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0) {
                // A reset can latch again during the controller callback.
                // CH32FV2x_V3x RM v2.5, §23.2.1.5–6.
                PollRegs.R8_USB_INT_FG.write(.{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1 });
                self.on_bus_reset_local();
                set_address(&self.interface, 0);
                // Keep INT_BUSY asserted until the stale endpoints are retired
                // (§23.2.1.1), then release only the sampled transfer.
                if (flags.RB_UIF_TRANSFER != 0)
                    PollRegs.R8_USB_INT_FG.write(.{ .RB_UIF_TRANSFER = 1 });
                log.debug("bus reset", .{});
                controller.on_bus_reset(&self.interface);
                // The next poll checks reset first in a fresh snapshot.
                return;
            }

            if (flags.RB_UIF_TRANSFER != 0) {
                const stv = PollRegs.R8_USB_INT_ST.read();
                const ep: u4 = @as(u4, stv.MASK_UIS_H_RES__MASK_UIS_ENDP);
                const token: u2 = @as(u2, stv.MASK_UIS_TOKEN);
                // INT_BUSY holds the transaction and DMA buffer until W1C.
                self.handle_transfer(ep, token, controller);
                // A revoked lifetime ends the poll. A detach stopped the SIE, and a reset
                // releases this TRANSFER in the next poll's reset branch.
                if (!self.interface.live()) return;
                PollRegs.R8_USB_INT_FG.write(.{ .RB_UIF_TRANSFER = 1 });
            }
        }

        fn handle_transfer(self: *Self, ep: u4, token: u2, controller: anytype) void {
            // The USBFS SETUP token reports an EP0 transaction even when
            // R8_USB_INT_ST carries other endpoint bits (RM §23.2.1.6 and
            // §23.2.2, and WCH EVT USBFS_IRQHandler's token-only SETUP case).
            if (token != TOKEN_SETUP and ep >= cfg.max_endpoints_count) return;
            if (token == TOKEN_SOF) return;
            log.debug("Got token: {} on ep{}", .{ token, ep });
            self.serving = true;
            defer self.serving = false;
            switch (token) {
                TOKEN_OUT => self.handle_out(ep, controller),
                TOKEN_SOF => {},
                TOKEN_IN => self.handle_in(ep, controller),
                TOKEN_SETUP => {
                    // The SETUP was copied by DMA before TRANSFER latched (RM v2.5
                    // §23.2.2.6). A later SETUP can still write the buffer under the
                    // hold: a second sample that differs drops this copy, and that
                    // SETUP's own TRANSFER follows the W1C.
                    var bytes: [8]u8 = undefined;
                    const buf = self.st(.ep0, .out).buf;
                    sample_ep0(&bytes, buf);
                    const stable = ep0_matches(&bytes, buf);
                    set_tx_ctrl(0, RES_NAK, TOG_DATA1, false);
                    set_rx_ctrl(0, RES_NAK, TOG_DATA1, false);
                    self.st(.ep0, .in).tx_busy = false;
                    self.st(.ep0, .out).rx_last_len = 0;
                    if (self.discard_ep0_setup or !stable) {
                        // A reply copied under the last hold may lie over this SETUP's
                        // bytes, or the copy is not stable: drop it undispatched. The
                        // request it superseded is retired.
                        self.retire_ep0();
                        return;
                    }
                    self.reset_ep0_data();
                    const setup: types.SetupPacket = @bitCast(bytes);
                    self.control.setup(&setup);
                    self.ep0_owned = true;
                    controller.on_setup_req(&self.interface, &setup);
                    // A detach or a reset revoked the configuration inside the request:
                    // no STALL or EP0 tail ("Exiting a revoked SETUP" in
                    // docs/design/usb-device.md).
                    if (!self.interface.live()) return;
                    // A reset latched during the callback overtakes its answer.
                    if (!ep0_current(&self.interface))
                        self.retire_ep0()
                    else if (self.control.needs_stall())
                        self.stall_control();
                },
            }
        }

        fn handle_out(self: *Self, ep: u4, controller: anytype) void {
            if (ep == 0 and self.ep0_owned) {
                if (self.ep0_listen) |listen| return self.handle_data0(listen, controller);
            }
            const len: u16 = Regs.R16_USB_RX_LEN;
            const stv = Regs.R8_USB_INT_ST.read();
            const rx_ctrl_reg: *volatile RegCtrl = &EP_Regs[ep].UEP_RX_CTRL;
            const rx_ctrl = rx_ctrl_reg.read();
            log.debug(
                "OUT ep{} len={} tog_ok={} rx_res={} rx_tog={}",
                .{ ep, len, stv.RB_UIS_TOG_OK, rx_ctrl.RES, rx_ctrl.TOG },
            );
            // CH32FV2x_V3x RM v2.2, 22.2.2 / 23.2.2: a duplicate OUT
            // must not consume data or advance the expected toggle, including EP0.
            if (stv.RB_UIS_TOG_OK == 0) return;

            if (ep == 0) {
                const next = toggle_next(rx_ctrl.TOG);
                if (!self.ep0_owned) {
                    set_rx_ctrl(0, RES_NAK, next, false);
                    return;
                }
                if (!self.control.out_packet()) {
                    // ACK a control-read status retry, and let TOG_OK filter
                    // the duplicate (USB 2.0 §8.6.4, CH32FV2x_V3x RM
                    // v2.5 §23.2.2.9, UEP_R_RES and UEP_R_TOG). The read is
                    // complete; the retry arm stays until the next SETUP or reset.
                    const status_out = self.control.direction == .in and self.control.answered;
                    set_rx_ctrl(0, if (status_out) RES_ACK else RES_NAK, next, false);
                    if (status_out) {
                        self.ep0_owned = false;
                        // The host has ended the data stage, so a SETUP that abandons
                        // the read is written after the last copy (the reply-copy rule):
                        // cleared even when the last chunk's IN completion went unseen.
                        self.discard_ep0_setup = false;
                    }
                    return;
                }
                // Data with no listen armed for it.
                self.stall_control();
                return;
            }

            const num: types.Endpoint.Num = @fromBackingInt(ep);
            const st_out = self.st(num, .out);

            // Only read if previously armed (ep_listen)
            if (!st_out.rx_armed) {
                return;
            }

            // Disarm immediately (NAK) to regain ownership.
            st_out.rx_armed = false;
            const next = toggle_next(current_rx_tog(ep));
            set_rx_ctrl(ep, RES_NAK, next, false);

            const n = @min(@as(usize, len), st_out.buf.len);
            st_out.rx_last_len = @as(u16, @intCast(n));

            self.call_on_buffer(.out, ep, controller);
        }

        /// A control write's data packet, served under its held TRANSFER with the
        /// post-copy guard ("WCH control-write guard" in docs/design/usb-device.md).
        fn handle_data0(self: *Self, listen: u16, controller: anytype) void {
            const len: u16 = Regs.R16_USB_RX_LEN;
            const tog_ok = Regs.R8_USB_INT_ST.read().RB_UIS_TOG_OK;
            // The first sample comes before any other work: a SETUP written into the
            // buffer between the packet's ACK and this read is not seen by the guard.
            const buf = self.st(.ep0, .out).buf;
            const n = @min(@as(usize, len), self.ep0_rx.len);
            sample_ep0(self.ep0_rx[0..n], buf);
            // A PID that differs from the armed toggle is a retransmission of a packet
            // already delivered (USB 2.0 §8.6.4): the listen stays armed at its PID.
            if (tog_ok == 0) return;

            var flags = PollRegs.R8_USB_INT_FG.read();
            // A reset retires the capture; the next poll's reset branch follows.
            if (flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0) return self.retire_ep0();
            if (flags.RB_UIF_FIFO_OV != 0 or len > listen or len > self.ep0_rx.len)
                return self.stall_control();

            // Post-copy guard. INT_ST describes the current transaction (RM v2.2
            // §23.2.1.6), not this held one, so it is not read again.
            flags = PollRegs.R8_USB_INT_FG.read();
            if (flags.RB_UIF_BUS_RST__RB_UIF_DETECT != 0 or flags.RB_UIF_TRANSFER == 0)
                return self.retire_ep0();
            if (flags.RB_UIF_FIFO_OV != 0) return self.stall_control();
            // A changed buffer is a SETUP's DMA write; its TRANSFER follows the W1C.
            if (Regs.R16_USB_RX_LEN != len or !ep0_matches(self.ep0_rx[0..n], buf))
                return self.retire_ep0();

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
            // The host took the reply copied into the EP0 buffer, so no SETUP lay under
            // it (the reply-copy rule): cleared before core can copy the next chunk.
            if (ep == 0) self.discard_ep0_setup = false;
            const num: types.Endpoint.Num = @fromBackingInt(ep);
            const st_in = self.st(num, .in);

            if (!st_in.tx_busy) return;

            // Mark free before calling on_buffer(), so EP0_IN logic can immediately queue next chunk.
            st_in.tx_busy = false;
            const next = toggle_next(current_tx_tog(ep));
            set_tx_ctrl(ep, RES_NAK, next, false);

            if (ep == 0) {
                if (!self.ep0_owned) return;
                if (self.control.direction == .out) {
                    // Status IN of a no-data request or control write: TRANSFER held
                    // by INT_BUSY proves it completed before any later SETUP. Only
                    // the pending address is committed; EP0 OUT stays closed.
                    if (ep0_current(&self.interface) and @hasDecl(@TypeOf(controller.*), "on_ep0_status_in"))
                        controller.on_ep0_status_in(&self.interface);
                    self.ep0_owned = false;
                    return;
                }
                // A control-read data packet. Its status OUT stays armed as set by
                // `ep_writev`; the expected PID is independent of TX (RM v2.5
                // §23.2.2.8–9).
            }

            // Notify controller/drivers of IN completion.
            self.call_on_buffer(.in, ep, controller);
        }

        // ---- VTable functions ------------------------------------------------

        fn set_address(_: *usb.DeviceInterface, addr: u7) void {
            log.debug("set_address to {}", .{addr});
            PollRegs.R8_USB_DEV_AD.modify(.{ .MASK_USB_ADDR = addr });
        }

        fn stall_control(self: *Self) void {
            // USB 2.0, 9.2.7 / 8.5.3.4; CH32FV2x_V3x RM v2.2,
            // 23.2.2.8-9, UEP_T_RES / UEP_R_RES.
            self.control = .{};
            self.ep0_owned = false;
            self.reset_ep0_data();
            self.st(.ep0, .in).tx_busy = false;
            set_tx_ctrl(0, RES_STALL, current_tx_tog(0), false);
            set_rx_ctrl(0, RES_STALL, current_rx_tog(0), false);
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
            // CH32FV2x_V3x RM v2.2, 23.2.2.2-5, endpoint mode registers:
            // clear both directions only after disarming every endpoint.
            PollRegs.R8_UEP4_1_MOD.write(.{});
            PollRegs.R8_UEP2_3_MOD__R8_UH_EP_MOD.write(.{});
            PollRegs.R8_UEP5_6_MOD.write(.{});
            PollRegs.R8_UEP7_MOD.write(.{});
        }

        fn ep_open(itf: *usb.DeviceInterface, desc_ptr: *const descriptor.Endpoint) void {
            const self: *Self = @fieldParentPtr("interface", itf);
            const desc = desc_ptr.*;
            const e = desc.endpoint;
            const ep_i: u4 = epn(e.num);
            assert(ep_i < cfg.max_endpoints_count);
            log.debug("ep_open ep{} dir={}", .{ ep_i, e.dir });

            const mps: u16 = desc.max_packet_size.native();
            assert(mps > 0 and mps <= 64);

            // Opening EP0 is configuration, not permission to answer: it would rewrite
            // the responses of the request that owns EP0, so it waits for that request
            // to end.
            if (ep_i == 0 and self.ep0_owned) return;

            const out_st = self.st(e.num, .out);
            const in_st = self.st(e.num, .in);
            const first_open = out_st.buf.len == 0;

            // We "open" the endpoint for both directions at once because the DMA buffers
            // must be contiguous
            // doing it like this will give us a contiguous buffer starting at the out buffer
            // but I don't really like it in separate calls.
            if (ep_i == 0) {
                if (out_st.buf.len == 0) {
                    out_st.buf = self.endpoint_alloc(64);
                    in_st.buf = out_st.buf;
                    @memset(out_st.buf[0..], 0x7e);
                }
            } else {
                if (out_st.buf.len == 0) {
                    out_st.buf = self.endpoint_alloc(64);
                    @memset(out_st.buf[0..], 0x7e);
                }
                if (in_st.buf.len == 0) {
                    in_st.buf = self.endpoint_alloc(64);
                    @memset(in_st.buf[0..], 0x7e);
                }
            }
            const ptr_val: u32 = @truncate(@intFromPtr(out_st.buf.ptr));

            const dma: *volatile Reg_U32 = &UEP_DMA[ep_i];
            dma.raw = ptr_val;

            if (first_open) {
                set_rx_ctrl(ep_i, RES_NAK, TOG_DATA0, false);
                set_tx_ctrl(ep_i, RES_NAK, TOG_DATA0, false);
            }
            // The host can configure again without a bus reset (SET_CONFIGURATION), so an
            // endpoint may be opened while a packet from its previous configuration is still
            // armed. The NAK below withdraws that packet; the software state has to follow, or
            // the next ep_listen panics and the next ep_writev refuses the data.
            switch (e.dir) {
                .out => {
                    set_rx_ctrl(ep_i, RES_NAK, TOG_DATA0, false);
                    out_st.rx_armed = false;
                    out_st.rx_last_len = 0;
                },
                .in => {
                    set_tx_ctrl(ep_i, RES_NAK, TOG_DATA0, false);
                    in_st.tx_busy = false;
                },
            }

            EP_Regs[ep_i].UEP_T_LEN.raw = 0;
            enable_endpoint(ep_i);
        }

        fn ep_listen(itf: *usb.DeviceInterface, ep_num: types.Endpoint.Num, len: types.PacketLength) void {
            log.debug("ep_listen ep{} len={}", .{ ep_num, len });
            const self: *Self = @fieldParentPtr("interface", itf);

            // EP0 data OUT is armed only when the current request asks for it, at the
            // packet's expected PID.
            if (ep_num == .ep0) {
                if (!ep0_current(itf)) return;
                self.control.listen();
                if (!self.control.out_data) return;
                self.ep0_listen = @intCast(@min(@as(usize, len), self.ep0_rx.len));
                set_rx_ctrl(0, RES_ACK, self.ep0_rx_pid, false);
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
            const st_out = self.st(ep_num, .out);
            const limit = @min(st_out.buf.len, @as(usize, @intCast(len)));
            st_out.rx_limit = @as(u16, @intCast(limit));
            st_out.rx_armed = true;
            st_out.rx_last_len = 0;

            asm volatile ("");
            const ep_i: u4 = epn(ep_num);
            set_rx_ctrl(ep_i, RES_ACK, current_rx_tog(ep_i), false);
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
            log.debug("ep_writev called for ep{} with {} chunks", .{ ep_num, vec.len });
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
                if (PollRegs.R8_USB_INT_FG.read().RB_UIF_BUS_RST__RB_UIF_DETECT != 0) {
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
                // Only the current request publishes, inside its TRANSFER hold.
                if (!ep0_current(itf)) return 0;
                self.control.reply();
                // A control read's status OUT is DATA1 (USB 2.0 §8.5.3).
                if (self.control.direction == .in)
                    set_rx_ctrl(0, RES_ACK, TOG_DATA1, false);
            }

            // Copy vector into DMA buffer (up to MPS/buffer size)
            var w: usize = 0;
            for (vec) |chunk| {
                if (w >= st_in.buf.len) break;
                const n = @min(chunk.len, st_in.buf.len - w);
                @memcpy(st_in.buf[w .. w + n], chunk[0..n]);
                w += n;
            }

            EP_Regs[ep_i].UEP_T_LEN.raw = @intCast(w);

            st_in.tx_busy = true;
            if (ep_num == .ep0 and self.control.direction == .out) {
                // The status IN of a control write or a no-data request is DATA1 (USB
                // 2.0 §8.5.3), whatever the register holds.
                set_tx_ctrl(0, RES_ACK, TOG_DATA1, false);
            } else set_tx_ctrl(ep_i, RES_ACK, current_tx_tog(ep_i), false);
            if (ep_num == .ep0 and w != 0) self.discard_ep0_setup = true;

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
        /// function, since nothing withdraws an armed packet; every other call writes only
        /// an endpoint at NAK and returns success. A bus reset latched at entry, or after
        /// the OUT call's arm, returns `Unavailable` with nothing more written.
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
                // packet is armed, or taken with its completion still latched.
                .in => if (self.st(ep.num, .in).tx_busy) {
                    self.stop();
                    return error.Detached;
                },
                .out => {
                    // An armed listen is kept and never written. A packet it accepted
                    // and the poll has not reported is not seen here: its TRANSFER,
                    // latched before the SETUP's, was served first (hypothesis O2).
                    if (self.st(ep.num, .out).rx_armed) return;
                    // Unarmed, the endpoint holds a reported packet at the NAK
                    // `handle_out` wrote: drop it and listen again.
                    self.arm_out(ep.num, replacement.?);
                    if (bus_reset_latched()) return error.Unavailable;
                },
            }
        }

        fn bus_reset_latched() bool {
            return PollRegs.R8_USB_INT_FG.read().RB_UIF_BUS_RST__RB_UIF_DETECT != 0;
        }

        /// Holds the SIE in reset with DMA off and the pull-up removed, as
        /// `usbfs_hw_init` resets it, and masks and clears every interrupt
        /// (CH32FV2x_V3x RM v2.5 §23.2.1.1 and Table 23-2, §§23.2.1.2, 23.2.1.5). No
        /// endpoint register or DMA buffer is touched; `init` rebuilds them.
        fn stop(self: *Self) void {
            PollRegs.R8_USB_CTRL.write(.{ .RB_UC_RST_SIE = 1, .RB_UC_CLR_ALL = 1 });
            PollRegs.R8_USB_INT_EN.write(.{});
            PollRegs.R8_USB_INT_FG.write(.{
                .RB_UIF_BUS_RST__RB_UIF_DETECT = 1,
                .RB_UIF_TRANSFER = 1,
                .RB_UIF_SUSPEND = 1,
                .RB_UIF_HST_SOF = 1,
                .RB_UIF_FIFO_OV = 1,
            });
            self.ep0_owned = false;
            self.core_stale = false;
            self.detached = .begin(usb_detach.min_hold_us);
        }

        // ---- HW init ---------------------------------------------------------

        fn usbfs_hw_init() void {
            log.info("USBFS hw_init starting", .{});

            // 1. SIE reset + FIFO clear
            PollRegs.R8_USB_CTRL.write(.{
                .RB_UC_RST_SIE = 1,
                .RB_UC_CLR_ALL = 1,
            });
            var i: u32 = 0;
            while (i < 1440) : (i += 1) { // ~10us at 144MHz
                asm volatile ("nop");
            }
            PollRegs.R8_USB_CTRL.write(.{}); // release reset

            // 2. Enable interrupt flags (polled, not NVIC-enabled)
            PollRegs.R8_USB_INT_EN.write(.{
                .RB_UIE_BUS_RST__RB_UIE_DETECT = 1,
                .RB_UIE_TRANSFER = 1,
                .RB_UIE_SUSPEND = 1,
            });

            // 3. Disable non-control endpoints. ep_open enables both hardware
            // directions so its contiguous OUT/IN DMA-buffer layout is used.
            PollRegs.R8_UEP4_1_MOD.write(.{});
            PollRegs.R8_UEP2_3_MOD__R8_UH_EP_MOD.write(.{});
            PollRegs.R8_UEP5_6_MOD.write(.{});
            PollRegs.R8_UEP7_MOD.write(.{});

            // 4. Clear all pending flags, reset address
            PollRegs.R8_USB_INT_FG.write(.{
                .RB_UIF_BUS_RST__RB_UIF_DETECT = 1,
                .RB_UIF_TRANSFER = 1,
                .RB_UIF_SUSPEND = 1,
                .RB_UIF_HST_SOF = 1,
                .RB_UIF_FIFO_OV = 1,
            });
            PollRegs.R8_USB_DEV_AD.write(.{});

            // 5. Enable DMA and make the SIE answer busy until software clears
            // UIF_TRANSFER. This prevents a following token from overwriting
            // the status of the transfer currently being processed.
            PollRegs.R8_USB_CTRL.write(.{
                .RB_UC_DMA_EN = 1,
                .RB_UC_INT_BUSY = 1,
            });

            // 6. Enable USB port with pull-down disabled
            PollRegs.UDEV_CTRL__UHOST_CTRL.write(.{
                .RB_UH_PORT_EN__RB_UD_PORT_EN = 1,
                .RB_UH_PD_DIS__RB_UD_PD_DIS = 1,
            });
        }
    };
}

/// Skeleton ISR; interrupt-driven operation is not implemented yet.
pub fn usbfs_interrupt_handler() callconv(microzig.cpu.riscv_calling_convention) void {
    Regs.R8_USB_INT_FG.write(Regs.R8_USB_INT_FG.read());
    @panic("USBFS interrupt-driven operation is not supported");
}

test "USBFS reset discards co-latched SETUP and standalone SETUP ignores endpoint bits" {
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
                test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_TRANSFER = 1;
            }
            if (self.second_reset) {
                self.second_reset = false;
                test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
            }
        }

        pub fn on_setup_req(self: *@This(), _: *usb.DeviceInterface, _: *const types.SetupPacket) void {
            self.setups += 1;
        }

        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: types.Endpoint) void {
            unreachable;
        }
    };
    var setup: [8]u8 align(4) = .{ 0, 9, 1, 0, 0, 0, 0, 0 }; // SET_CONFIGURATION(1)
    var dev = test_device(Device, &setup);
    var ctl: Controller = .{};
    // Raw R8_USB_INT_ST captured during the Pi's descriptor timeouts:
    // SETUP in bits 5:4 with 0xe in the low nibble.
    test_poll_regs.R8_USB_INT_ST.raw = 0xbe;

    set_tx_ctrl(0, RES_ACK, TOG_DATA1, false);
    test_poll_regs.R8_USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1, .RB_UIF_TRANSFER = 1 };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(0, ctl.setups);
    try std.testing.expectEqual(TestFlags{}, test_poll_regs.R8_USB_INT_FG.pending);

    test_poll_regs.R8_USB_INT_FG.pending = .{ .RB_UIF_TRANSFER = 1 };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.setups);
    // A flag outside the reset snapshot remains pending.
    ctl.setup_during_reset = true;
    test_poll_regs.R8_USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1 };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(1, test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_TRANSFER);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.setups);

    // A SETUP that arrived before a second reset must be discarded.
    const resets = ctl.resets;
    const setups = ctl.setups;
    ctl.setup_during_reset = true;
    ctl.second_reset = true;
    test_poll_regs.R8_USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1 };
    dev.poll(false, &ctl);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(resets + 2, ctl.resets);
    try std.testing.expectEqual(setups, ctl.setups);
}

test "USBFS control read keeps DATA1 status OUT armed through IN completion" {
    const Device = Polled(.{}, .{});
    const Controller = struct {
        completions: usize = 0,

        pub fn on_setup_req(_: *@This(), itf: *usb.DeviceInterface, _: *const types.SetupPacket) void {
            _ = Device.ep_writev(itf, .ep0, &.{&@as([64]u8, @splat(0xA1))});
        }

        pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            std.debug.assert(ep.dir == .in and ep.num == .ep0);
            self.completions += 1;
            if (self.completions == 1) _ = Device.ep_writev(itf, .ep0, &.{"B"});
        }
    };
    var setup: [8]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 65, 0 }; // GET_DESCRIPTOR, wLength=65
    var tx: [64]u8 align(4) = undefined;
    var dev = test_device(Device, &setup);
    dev.st(.ep0, .in).buf = &tx;
    var ctl: Controller = .{};

    dev.handle_transfer(0, TOKEN_SETUP, &ctl);
    try std.testing.expectEqual(TOG_DATA1, current_rx_tog(0));
    for (1..3) |completions| {
        dev.handle_transfer(0, TOKEN_IN, &ctl);
        try std.testing.expectEqual(completions, ctl.completions);
        const rx = EP_Regs[0].UEP_RX_CTRL.read();
        try std.testing.expectEqual(RES_ACK, rx.RES);
        try std.testing.expectEqual(TOG_DATA1, rx.TOG);
    }

    Regs.R16_USB_RX_LEN = 0;
    Regs.R8_USB_INT_ST.raw = 1; // The DATA1 OUT matched.
    dev.handle_transfer(0, TOKEN_OUT, &ctl);
    const rx = EP_Regs[0].UEP_RX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, rx.RES);
    try std.testing.expectEqual(TOG_DATA0, rx.TOG);

    Regs.R8_USB_INT_ST.raw = 0; // The host repeats DATA1 after losing the ACK.
    dev.handle_transfer(0, TOKEN_OUT, &ctl);
    try std.testing.expectEqual(rx, EP_Regs[0].UEP_RX_CTRL.read());
    try std.testing.expectEqual(2, ctl.completions);
}

test "USBFS EP3 IN clears stale high transmit length bits before arming" {
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.endpoints = @splat(@splat(.{}));
    test_poll_regs.R8_USB_INT_FG.pending = .{};
    var tx: [64]u8 align(4) = undefined;
    dev.st(.ep3, .in).buf = &tx;
    set_tx_ctrl(3, RES_NAK, TOG_DATA0, false);

    // RM §23.2.2.7: EP3 implements length bits 9:8 at 0x5000003d.
    const ep3_length = microzig.testing_io.fs_ep_regs[0x0c..0x0e];
    ep3_length.* = .{ 0xff, 0x03 };

    const payload: [64]u8 = @splat(0xa5);
    try std.testing.expectEqual(payload.len, Device.ep_writev(&dev.interface, .ep3, &.{&payload}));
    try std.testing.expectEqualSlices(u8, &.{ 64, 0 }, ep3_length);
    try std.testing.expectEqualSlices(u8, &payload, &tx);
    try std.testing.expectEqual(RES_ACK, EP_Regs[3].UEP_TX_CTRL.read().RES);
}

fn test_device(comptime Device: type, ep0: []align(4) u8) Device {
    var dev: Device = undefined;
    dev.interface = .{ .vtable = &Device.vtable };
    dev.endpoints = @splat(@splat(.{}));
    dev.control = .{};
    dev.ep0_owned = false;
    dev.serving = false;
    dev.discard_ep0_setup = false;
    dev.reset_ep0_data();
    dev.detached = null;
    dev.st(.ep0, .out).buf = ep0;
    dev.st(.ep0, .in).buf = ep0;
    test_poll_regs.R8_USB_INT_FG.pending = .{};
    set_tx_ctrl(0, RES_NAK, TOG_DATA0, false);
    set_rx_ctrl(0, RES_NAK, TOG_DATA0, false);
    return dev;
}

/// Latches one transaction for `poll`: CH32FV2x_V3x RM v2.5 §23.2.1.6, R8_USB_INT_ST.
fn test_transfer(token: u2, ep: u4) void {
    test_poll_regs.R8_USB_INT_ST.write(.{ .MASK_UIS_TOKEN = token, .MASK_UIS_H_RES__MASK_UIS_ENDP = ep });
    test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_TRANSFER = 1;
}

/// Records what the HAL hands the controller for EP0.
const TestEp0Controller = struct {
    request: enum { reply, ack, listen, refuse } = .reply,
    reset_during_setup: bool = false,
    /// Runs in the SETUP callback before its answer.
    during_setup: ?*const fn () void = null,
    setups: usize = 0,
    last: [8]u8 = undefined,
    status_in: usize = 0,
    buffers: usize = 0,
    written: ?types.PacketLength = null,

    pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, packet: *const types.SetupPacket) void {
        self.setups += 1;
        self.last = @bitCast(packet.*);
        if (self.reset_during_setup) test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
        if (self.during_setup) |hook| hook();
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

test "USBFS open and reset leave EP0 OUT at NAK" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = undefined;
    var dev = test_device(Device, &buf);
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

test "USBFS status IN commits the address once and leaves EP0 OUT closed" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0, 5, 9, 0, 0, 0, 0, 0 } ++ @as([56]u8, @splat(0)); // SET_ADDRESS(9)
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{ .request = .ack };
    test_transfer(TOKEN_SETUP, 0);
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

const fs_get_descriptor = [8]u8{ 0x80, 6, 0, 1, 0, 0, 18, 0 };
const fs_set_address = [8]u8{ 0, 5, 9, 0, 0, 0, 0, 0 };
const fs_set_configuration = [8]u8{ 0, 9, 1, 0, 0, 0, 0, 0 };
const fs_set_line_coding = [8]u8{ 0x21, 0x20, 0, 0, 0, 0, 7, 0 };
/// SET_REPORT(Output) with a 72-byte report: one full packet and one of 8 bytes.
const fs_set_report_72 = [8]u8{ 0x21, 0x09, 0, 2, 0, 0, 72, 0 };
const fs_line_coding = [7]u8{ 0x80, 0x25, 0, 0, 0, 0, 8 };
const fs_report_72: [72]u8 = blk: {
    var bytes: [72]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 7 + 1);
    break :blk bytes;
};

/// EP0's DMA buffer, shared by both directions as `ep_open` shares it.
var fs_ep0: [64]u8 align(4) = undefined;

fn fs_ep0_device(comptime Device: type) Device {
    @memset(&fs_ep0, 0);
    test_poll_regs.before_sample = null;
    Regs.R8_USB_INT_ST.raw = 0;
    return test_device(Device, &fs_ep0);
}

/// The host's SETUP: its bytes DMA-written into the EP0 buffer, then its TRANSFER.
fn fs_host_setup(dev: anytype, ctl: anytype, bytes: [8]u8) void {
    @memcpy(fs_ep0[0..8], &bytes);
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, ctl);
}

/// One EP0 OUT packet: DMA-written, with its RX_LEN and TOG_OK, then its TRANSFER.
fn fs_host_out0(dev: anytype, ctl: anytype, bytes: []const u8, tog_ok: bool) void {
    @memcpy(fs_ep0[0..bytes.len], bytes);
    Regs.R16_USB_RX_LEN = @intCast(bytes.len);
    Regs.R8_USB_INT_ST.raw = @intFromBool(tog_ok);
    test_transfer(TOKEN_OUT, 0);
    dev.poll(false, ctl);
    Regs.R8_USB_INT_ST.raw = 0;
}

fn fs_host_in0(dev: anytype, ctl: anytype) void {
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, ctl);
}

fn fs_rx() @TypeOf(EP_Regs[0].UEP_RX_CTRL.read()) {
    return EP_Regs[0].UEP_RX_CTRL.read();
}

fn fs_tx() @TypeOf(EP_Regs[0].UEP_TX_CTRL.read()) {
    return EP_Regs[0].UEP_TX_CTRL.read();
}

/// EP0 as a hook saw it inside a callback.
const FS_HoldSeen = struct { transfer: u1, tx: u2, tx_tog: u1, rx: u2 };
var fs_hold_seen: ?FS_HoldSeen = null;

fn fs_record_hold() void {
    fs_hold_seen = .{
        .transfer = test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_TRANSFER,
        .tx = fs_tx().RES,
        .tx_tog = fs_tx().TOG,
        .rx = fs_rx().RES,
    };
}

/// A SETUP's bytes DMA-written into the EP0 buffer, its TRANSFER not yet latched.
fn fs_dma_set_address() void {
    @memcpy(fs_ep0[0..8], &fs_set_address);
}

fn fs_rx_tog_data0() void {
    set_rx_ctrl(0, fs_rx().RES, TOG_DATA0, false);
}

fn fs_rx_tog_data1() void {
    set_rx_ctrl(0, fs_rx().RES, TOG_DATA1, false);
}

fn fs_tx_tog_data0() void {
    set_tx_ctrl(0, fs_tx().RES, TOG_DATA0, false);
}

/// A control write's SETUP through `poll`, which must leave its first listen armed.
fn fs_write_setup(dev: anytype, ctl: *usb_detach.testing.Writer, setup: [8]u8) !void {
    fs_host_setup(dev, ctl, setup);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(RES_ACK, fs_rx().RES);
    try std.testing.expectEqual(TOG_DATA1, fs_rx().TOG);
}

test "USBFS delivers an EP0 OUT capture once after a clean second sample" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .after_answer = fs_record_hold };
    try fs_write_setup(&dev, &ctl, fs_set_line_coding);

    fs_hold_seen = null;
    fs_host_out0(&dev, &ctl, &fs_line_coding, true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &fs_line_coding, ctl.data[0..ctl.len]);
    // Status IN was published inside the held TRANSFER, before its W1C.
    try std.testing.expectEqual(FS_HoldSeen{ .transfer = 1, .tx = RES_ACK, .tx_tog = TOG_DATA1, .rx = RES_NAK }, fs_hold_seen.?);
    try std.testing.expectEqual(0, EP_Regs[0].UEP_T_LEN.raw);
    try std.testing.expectEqual(0, test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_TRANSFER);

    fs_host_in0(&dev, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    try std.testing.expectEqual(1, ctl.packets);
}

test "USBFS retires an EP0 OUT capture when the EP0 buffer changes between samples" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try fs_write_setup(&dev, &ctl, fs_set_line_coding);

    // The SETUP's DMA write lands between the copy and the second sample.
    test_poll_regs.before_sample = .{ .nth = 2, .action = fs_dma_set_address };
    fs_host_out0(&dev, &ctl, &fs_line_coding, true);
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expectEqual(RES_NAK, fs_rx().RES);
    try std.testing.expectEqual(RES_NAK, fs_tx().RES);
    try std.testing.expect(!dev.ep0_owned);

    // The SETUP's own TRANSFER after the W1C is dispatched with its bytes.
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{ fs_set_line_coding, fs_set_address }, ctl.requests[0..ctl.setups]);
}

test "USBFS delivers a capture a SETUP overwrote before the first sample" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try fs_write_setup(&dev, &ctl, fs_set_line_coding);

    // The residual edge: the write lands before the first sample, so both samples hold
    // the SETUP's bytes and nothing the guard reads changes.
    test_poll_regs.before_sample = .{ .nth = 1, .action = fs_dma_set_address };
    fs_host_out0(&dev, &ctl, &fs_line_coding, true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqualSlices(u8, fs_set_address[0..7], ctl.data[0..ctl.len]);

    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{ fs_set_line_coding, fs_set_address }, ctl.requests[0..ctl.setups]);
}

test "USBFS drops a SETUP copy whose second sample differs" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_poll_regs.before_sample = .{ .nth = 2, .action = fs_dma_set_address };
    fs_host_setup(&dev, &ctl, fs_get_descriptor);
    try std.testing.expectEqual(0, ctl.setups);
    try std.testing.expectEqual(RES_NAK, fs_rx().RES);
    try std.testing.expectEqual(RES_NAK, fs_tx().RES);

    // The later SETUP's TRANSFER is served with its own bytes.
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{fs_set_address}, ctl.requests[0..ctl.setups]);
}

test "USBFS delivers a multi-packet control write packet by packet" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    // Each listen finds R_TOG at the wrong PID and writes the expected one.
    var ctl: usb_detach.testing.Writer = .{
        .listens = &.{ 64, 64 },
        .during_setup = fs_rx_tog_data0,
        .after_read = fs_rx_tog_data1,
    };
    try fs_write_setup(&dev, &ctl, fs_set_report_72);

    fs_host_out0(&dev, &ctl, fs_report_72[0..64], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(RES_ACK, fs_rx().RES);
    try std.testing.expectEqual(TOG_DATA0, fs_rx().TOG);

    fs_host_out0(&dev, &ctl, fs_report_72[64..], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &fs_report_72, ctl.data[0..ctl.len]);
    try std.testing.expectEqual(RES_ACK, fs_tx().RES);
    fs_host_in0(&dev, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
}

test "USBFS keeps a listen armed after a packet without TOG_OK" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try fs_write_setup(&dev, &ctl, fs_set_report_72);
    fs_host_out0(&dev, &ctl, fs_report_72[0..64], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(TOG_DATA0, fs_rx().TOG);

    // The host lost the ACK and sends the first packet again, as DATA1.
    fs_host_out0(&dev, &ctl, fs_report_72[0..64], false);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(RES_ACK, fs_rx().RES);
    try std.testing.expectEqual(TOG_DATA0, fs_rx().TOG);

    fs_host_out0(&dev, &ctl, fs_report_72[64..], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &fs_report_72, ctl.data[0..ctl.len]);
}

fn fs_latch_reset_flag() void {
    test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
}

test "USBFS retires a data capture when a reset latches during the copy" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try fs_write_setup(&dev, &ctl, fs_set_report_72);
    fs_host_out0(&dev, &ctl, fs_report_72[0..64], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(RES_ACK, fs_rx().RES);

    test_poll_regs.before_sample = .{ .nth = 1, .action = fs_latch_reset_flag };
    fs_host_out0(&dev, &ctl, fs_report_72[64..], true);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(RES_NAK, fs_rx().RES);
    try std.testing.expectEqual(RES_NAK, fs_tx().RES);
    try std.testing.expectEqual(0, ctl.resets);

    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(0, ctl.status_in);
}

test "USBFS STALLs a data packet longer than its listen" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 8 } };
    try fs_write_setup(&dev, &ctl, fs_set_report_72);
    fs_host_out0(&dev, &ctl, fs_report_72[0..64], true);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(RES_ACK, fs_rx().RES);

    fs_host_out0(&dev, &ctl, fs_report_72[63..], true);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(RES_STALL, fs_rx().RES);
    try std.testing.expectEqual(RES_STALL, fs_tx().RES);
}

test "USBFS control-write status IN sets T_TOG to DATA1" {
    const Device = Polled(.{}, .{});
    // A single-packet write whose T_TOG reads DATA0 before its status, and a control.
    for ([_]?*const fn () void{ fs_tx_tog_data0, null }) |flip| {
        var dev = fs_ep0_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .after_read = flip };
        try fs_write_setup(&dev, &ctl, fs_set_line_coding);
        fs_host_out0(&dev, &ctl, &fs_line_coding, true);
        try std.testing.expectEqual(1, ctl.packets);
        try std.testing.expectEqual(RES_ACK, fs_tx().RES);
        try std.testing.expectEqual(TOG_DATA1, fs_tx().TOG);
    }
    // A no-data request whose T_TOG reads DATA0 after the SETUP branch's write.
    var dev = fs_ep0_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .during_setup = fs_tx_tog_data0 };
    fs_host_setup(&dev, &ctl, fs_set_configuration);
    try std.testing.expectEqual(RES_ACK, fs_tx().RES);
    try std.testing.expectEqual(TOG_DATA1, fs_tx().TOG);
}

test "USBFS drops the SETUP that follows a reply copied under the hold" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    // During A's held TRANSFER, B's bytes land in the buffer before A's reply is copied
    // over them.
    var ctl: TestEp0Controller = .{ .during_setup = fs_dma_set_address };
    fs_host_setup(&dev, &ctl, fs_get_descriptor);
    try std.testing.expectEqual(@as(?types.PacketLength, 64), ctl.written);

    // B's TRANSFER after the W1C finds A's reply in the buffer.
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(RES_NAK, fs_rx().RES);
    try std.testing.expectEqual(RES_NAK, fs_tx().RES);

    // The host's software sends B again.
    fs_host_setup(&dev, &ctl, fs_set_address);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqual(fs_set_address, ctl.last);
}

test "USBFS serves the SETUP after a reply the host took" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: TestEp0Controller = .{};
    fs_host_setup(&dev, &ctl, fs_get_descriptor);
    fs_host_in0(&dev, &ctl);
    try std.testing.expectEqual(1, ctl.buffers);
    fs_host_setup(&dev, &ctl, fs_set_address);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqual(fs_set_address, ctl.last);
    fs_host_in0(&dev, &ctl);

    // A zero-length reply copies nothing and sets no flag.
    ctl.request = .ack;
    fs_host_setup(&dev, &ctl, fs_set_address);
    fs_host_setup(&dev, &ctl, fs_set_configuration);
    try std.testing.expectEqual(4, ctl.setups);
    try std.testing.expectEqual(fs_set_configuration, ctl.last);
}

test "USBFS serves the SETUP after a control read's status OUT whose last IN went unseen" {
    const Device = Polled(.{}, .{});
    var dev = fs_ep0_device(Device);
    var ctl: TestEp0Controller = .{};
    fs_host_setup(&dev, &ctl, fs_get_descriptor);
    try std.testing.expectEqual(@as(?types.PacketLength, 64), ctl.written);

    // The host's ACK of the reply is lost on the bus: no IN completion. The host goes
    // on to the status stage, and the DATA1 status OUT completes the read.
    fs_host_out0(&dev, &ctl, "", true);
    try std.testing.expectEqual(0, ctl.buffers);
    try std.testing.expect(!dev.ep0_owned);

    fs_host_setup(&dev, &ctl, fs_set_address);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqual(fs_set_address, ctl.last);
}

test "USBFS refuses EP0 publication outside an owned transfer" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = undefined;
    var dev = test_device(Device, &buf);
    try std.testing.expectEqual(0, Device.ep_writev(&dev.interface, .ep0, &.{"stale"}));
    Device.ep_listen(&dev.interface, .ep0, 64);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    try std.testing.expect(!dev.st(.ep0, .in).tx_busy);
}

test "USBFS bus reset latched during a SETUP callback vetoes its reply" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 18, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{ .reset_during_setup = true };
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(RES_NAK, EP_Regs[0].UEP_RX_CTRL.read().RES);
    test_poll_regs.R8_USB_INT_FG.pending = .{};
}

test "USBFS FIFO overflow retires the owned EP0 transfer before a co-latched completion" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 255, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(@as(?types.PacketLength, 64), ctl.written);

    test_transfer(TOKEN_IN, 0);
    test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_FIFO_OV = 1;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.buffers);
    try std.testing.expectEqual(RES_STALL, EP_Regs[0].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(RES_STALL, EP_Regs[0].UEP_RX_CTRL.read().RES);
}

test "USBFS refuses to reopen EP0 during an owned transfer" {
    const Device = Polled(.{}, .{});
    var buf: [64]u8 align(4) = .{ 0x80, 6, 0, 1, 0, 0, 255, 0 } ++ @as([56]u8, @splat(0)); // GET_DESCRIPTOR
    var dev = test_device(Device, &buf);
    var ctl: TestEp0Controller = .{};
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, &ctl);
    const tx = EP_Regs[0].UEP_TX_CTRL.raw;
    const rx = EP_Regs[0].UEP_RX_CTRL.raw;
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
    try std.testing.expect(dev.st(.ep0, .in).tx_busy);
}

/// One SETUP through `poll`, with nothing after it.
fn fs_setup_only(dev: anytype, probe: anytype, packet: types.SetupPacket) void {
    @memcpy(dev.st(.ep0, .out).buf[0..8], std.mem.asBytes(&packet));
    test_transfer(TOKEN_SETUP, 0);
    dev.poll(false, probe);
}

/// One SETUP through `poll`, and its status IN if the request was answered.
fn fs_setup(dev: anytype, probe: anytype, packet: types.SetupPacket) void {
    fs_setup_only(dev, probe, packet);
    if (EP_Regs[0].UEP_TX_CTRL.read().RES != RES_ACK) return;
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, probe);
}

/// A bus reset and SET_CONFIGURATION(1) through `poll`.
fn fs_enumerate(dev: anytype, probe: anytype) void {
    test_poll_regs.R8_USB_INT_FG.pending = .{ .RB_UIF_BUS_RST__RB_UIF_DETECT = 1 };
    dev.poll(false, probe);
    fs_setup(dev, probe, usb_detach.testing.set_configuration(1));
}

/// One OUT packet the host sent to `ep`, through `poll`.
fn fs_out(dev: anytype, probe: anytype, ep: u4, data: []const u8) void {
    @memcpy(dev.st(@fromBackingInt(ep), .out).buf[0..data.len], data);
    Regs.R16_USB_RX_LEN = @intCast(data.len);
    Regs.R8_USB_INT_ST.raw = 1; // TOG_OK
    test_transfer(TOKEN_OUT, ep);
    dev.poll(false, probe);
}

/// The register and buffer state when the controller callback that detached returned.
var fs_sentinel: struct {
    /// EP0's TX and RX responses as the callback left them.
    ep0: [2]u2,
    regs: @TypeOf(test_poll_regs),
    ep: @TypeOf(microzig.testing_io.fs_ep_regs),
    pool: [max_buffer_pool_size]u8,
} = undefined;
var fs_sentinel_pool: []const u8 = &.{};

/// Marks every flag pending and fills the endpoint registers and DMA buffers with a
/// pattern no HAL write produces, so that any write after the callback shows, and
/// records the state the stopped controller must keep until its fresh init.
fn fs_sentinel_arm() void {
    fs_sentinel.ep0 = .{ EP_Regs[0].UEP_TX_CTRL.read().RES, EP_Regs[0].UEP_RX_CTRL.read().RES };
    @memset(&microzig.testing_io.fs_ep_regs, 0xa5);
    @memset(@constCast(fs_sentinel_pool), 0xa5);
    test_poll_regs.R8_USB_INT_FG.pending = @bitCast(@as(u8, 0x1f));
    test_poll_regs.R8_USB_INT_FG.reads = 0;
    fs_sentinel.regs = test_poll_regs;
    fs_sentinel.ep = microzig.testing_io.fs_ep_regs;
    @memcpy(fs_sentinel.pool[0..fs_sentinel_pool.len], fs_sentinel_pool);
}

fn fs_sentinel_check() !void {
    try std.testing.expectEqualDeep(fs_sentinel.regs, test_poll_regs);
    try std.testing.expectEqualSlices(u8, &fs_sentinel.ep, &microzig.testing_io.fs_ep_regs);
    try std.testing.expectEqualSlices(u8, fs_sentinel.pool[0..fs_sentinel_pool.len], fs_sentinel_pool);
}

test "USBFS DTR fall with OUT and IN data pending detaches, holds the bus and reattaches fresh" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    dev.init();
    var probe: t.Probe = .{};
    fs_enumerate(&dev, &probe);
    fs_setup(&dev, &probe, t.line_state(true));
    try std.testing.expectEqual(usb_detach.testing.Phase.open, probe.serial().?.session().phase);

    const out_ep = probe.bulk().out;
    const in_ep = probe.bulk().in;
    // The host sent OUT data nobody read, and IN data is armed that the host never took.
    fs_out(&dev, &probe, out_ep, "old out");
    try std.testing.expectEqual(6, probe.serial().?.write("old in"));
    try std.testing.expect(probe.serial().?.flush());
    try std.testing.expectEqual(RES_ACK, EP_Regs[in_ep].UEP_TX_CTRL.read().RES);

    usb_detach.test_now_us = 1000;
    fs_sentinel_pool = &dev.pool;
    probe.after_setup = fs_sentinel_arm;
    const setups = probe.setups;
    const buffers = probe.buffers;
    fs_setup_only(&dev, &probe, t.line_state(false));
    probe.after_setup = null;
    try std.testing.expectEqual(setups + 1, probe.setups);
    try fs_sentinel_check();

    // SIE reset held, DMA off and the pull-up removed (RM v2.5 §23.2.1.1, Table 23-2),
    // with every interrupt masked (§23.2.1.2).
    const ctrl = test_poll_regs.R8_USB_CTRL.read();
    try std.testing.expectEqual(1, ctrl.RB_UC_RST_SIE);
    try std.testing.expectEqual(0, ctrl.RB_UC_DMA_EN);
    try std.testing.expectEqual(0, ctrl.MASK_UC_SYS_CTRL_RB_UC_DEV_PU_EN);
    try std.testing.expectEqual(0, test_poll_regs.R8_USB_INT_EN.raw);
    // No EP0 reply or STALL inside the request either.
    try std.testing.expectEqual([2]u2{ RES_NAK, RES_NAK }, fs_sentinel.ep0);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expect(probe.serial() == null);

    // The pull-up stays off for at least the minimum, and nothing is touched meanwhile.
    usb_detach.test_now_us = 1000 + usb_detach.min_hold_us;
    dev.poll(false, &probe);
    try fs_sentinel_check();

    // A latch left from before the stop is consumed by the fresh init, not dispatched.
    test_poll_regs.R8_USB_INT_FG.pending = .{ .RB_UIF_TRANSFER = 1, .RB_UIF_SUSPEND = 1 };
    usb_detach.test_now_us += 1;
    dev.poll(false, &probe);
    try std.testing.expectEqual(TestFlags{}, test_poll_regs.R8_USB_INT_FG.pending);
    try std.testing.expectEqual(buffers, probe.buffers);
    try std.testing.expectEqual(setups + 1, probe.setups);
    const fresh = test_poll_regs.R8_USB_CTRL.read();
    try std.testing.expectEqual(0, fresh.RB_UC_RST_SIE);
    try std.testing.expectEqual(0b10, fresh.MASK_UC_SYS_CTRL_RB_UC_DEV_PU_EN);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(dev.interface.retire_by_detach);
    try std.testing.expect(!dev.ep0_owned);

    // The next enumeration carries no old byte in either direction.
    fs_enumerate(&dev, &probe);
    const serial = probe.serial().?;
    try std.testing.expectEqual(usb_detach.testing.Phase.initial, serial.session().phase);
    try std.testing.expect(serial.session().tx_idle);
    fs_setup(&dev, &probe, t.line_state(true));
    try std.testing.expect(dev.interface.live());
    try std.testing.expectEqual(usb_detach.testing.Phase.open, serial.session().phase);
    fs_out(&dev, &probe, out_ep, "new");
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

fn fs_latch_reset() void {
    test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_BUS_RST__RB_UIF_DETECT = 1;
}

test "USBFS reset latched during a completion callback exits the poll and is consumed first" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    dev.init();
    var probe: t.Probe = .{};
    fs_enumerate(&dev, &probe);
    fs_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    // A full packet leaves its terminating ZLP to the completion callback.
    try std.testing.expectEqual(64, serial.write(&@as([64]u8, @splat('x'))));
    probe.before_buffer = fs_latch_reset;
    test_transfer(TOKEN_IN, in_ep);
    dev.poll(false, &probe);
    probe.before_buffer = null;
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(usb_detach.testing.Phase.fault, serial.session().phase);
    // The ZLP was not armed and the poll left TRANSFER for the reset branch.
    try std.testing.expectEqual(RES_NAK, EP_Regs[in_ep].UEP_TX_CTRL.read().RES);
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);
    try std.testing.expectEqual(1, test_poll_regs.R8_USB_INT_FG.pending.RB_UIF_TRANSFER);

    const buffers = probe.buffers;
    const resets = probe.resets;
    dev.poll(false, &probe);
    try std.testing.expectEqual(resets + 1, probe.resets);
    try std.testing.expectEqual(buffers, probe.buffers);
    try std.testing.expectEqual(TestFlags{}, test_poll_regs.R8_USB_INT_FG.pending);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(probe.serial() == null);
}

test "USBFS refusal on an open idle data IN endpoint stops the function before returning" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    dev.init();
    var probe: t.Probe = .{};
    fs_enumerate(&dev, &probe);
    fs_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    // A HAL that still marks the endpoint busy while the class submits to it idle.
    dev.st(@fromBackingInt(in_ep), .in).tx_busy = true;
    usb_detach.test_now_us = 1000;
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
    const ctrl = test_poll_regs.R8_USB_CTRL.read();
    try std.testing.expectEqual(1, ctrl.RB_UC_RST_SIE);
    try std.testing.expectEqual(0, ctrl.MASK_UC_SYS_CTRL_RB_UC_DEV_PU_EN);
    try std.testing.expectEqual(0, test_poll_regs.R8_USB_INT_EN.raw);

    // After the hold the fresh attachment retires the old configuration in core first.
    const resets = probe.resets;
    usb_detach.test_now_us = 1000 + usb_detach.min_hold_us + 1;
    dev.poll(false, &probe);
    try std.testing.expectEqual(resets + 1, probe.resets);
    try std.testing.expect(probe.serial() == null);
    try std.testing.expect(dev.interface.live());
    fs_enumerate(&dev, &probe);
    try std.testing.expectEqual(t.Phase.initial, probe.serial().?.session().phase);
}

test "USBFS data submission that finds a reset latched revokes the configuration without arming" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev: Device = undefined;
    dev.init();
    var probe: t.Probe = .{};
    fs_enumerate(&dev, &probe);
    fs_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    fs_latch_reset();
    EP_Regs[in_ep].UEP_T_LEN.raw = 0x3ff;
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(RES_NAK, EP_Regs[in_ep].UEP_TX_CTRL.read().RES);
    try std.testing.expectEqual(0x3ff, EP_Regs[in_ep].UEP_T_LEN.raw);
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);

    dev.poll(false, &probe);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(probe.serial() == null);
}

// ---- In-place session retirement ("WCH retirement without a fence") ----

/// A device that retires in place, whatever the modelled chip's default.
const InPlaceDevice = Polled(.{}, .{ .retire_in_place = true });

test "USBFS selects in-place retirement by default" {
    // The host tests model a CH32V307.
    try std.testing.expect(@import("variant").chip == .v307);
    try std.testing.expect(in_place_retirement);
    comptime {
        for ([_]@TypeOf(@import("variant").chip){ .v30x, .v30x_d8c, .v307 }) |chip|
            assert(retires_in_place_by_default(chip));
        for ([_]@TypeOf(@import("variant").chip){ .v203_d6, .v203_d8, .v208 }) |chip|
            assert(!retires_in_place_by_default(chip));
    }
}

/// A fresh in-place device, enumerated, with the CDC session opened by a rise from
/// Initial, which calls no hook.
fn fs_open_in_place(dev: *InPlaceDevice, probe: anytype) !void {
    dev.init();
    fs_enumerate(dev, probe);
    fs_setup(dev, probe, usb_detach.testing.line_state(true));
    try std.testing.expectEqual(usb_detach.testing.Phase.open, probe.serial().?.session().phase);
}

/// The data endpoints' transmit lengths, which only an IN arm writes.
fn fs_data_t_lens() [7]u16 {
    var lens: [7]u16 = undefined;
    for (&lens, 1..) |*len, ep| len.* = EP_Regs[ep].UEP_T_LEN.raw;
    return lens;
}

/// The function is running, attached and not held in reset.
fn fs_expect_attached(dev: anytype) !void {
    const ctrl = test_poll_regs.R8_USB_CTRL.read();
    try std.testing.expectEqual(0, ctrl.RB_UC_RST_SIE);
    try std.testing.expectEqual(0b10, ctrl.MASK_UC_SYS_CTRL_RB_UC_DEV_PU_EN);
    try std.testing.expect(dev.detached == null);
    try std.testing.expect(dev.interface.live());
}

/// The function is stopped: SIE reset held and the pull-up removed.
fn fs_expect_stopped(dev: anytype) !void {
    const ctrl = test_poll_regs.R8_USB_CTRL.read();
    try std.testing.expectEqual(1, ctrl.RB_UC_RST_SIE);
    try std.testing.expectEqual(0, ctrl.MASK_UC_SYS_CTRL_RB_UC_DEV_PU_EN);
    try std.testing.expectEqual(0, test_poll_regs.R8_USB_INT_EN.raw);
    try std.testing.expect(dev.detached != null);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
}

/// SET_LINE_CODING at `bit_rate` through `poll`: SETUP, data packet and status IN.
fn fs_set_bit_rate(dev: anytype, probe: anytype, bit_rate: u32) !void {
    fs_setup_only(dev, probe, @bitCast(fs_set_line_coding));
    var coding = fs_line_coding;
    std.mem.writeInt(u32, coding[0..4], bit_rate, .little);
    @memcpy(dev.st(.ep0, .out).buf[0..coding.len], &coding);
    Regs.R16_USB_RX_LEN = coding.len;
    Regs.R8_USB_INT_ST.raw = 1; // TOG_OK
    test_transfer(TOKEN_OUT, 0);
    dev.poll(false, probe);
    Regs.R8_USB_INT_ST.raw = 0;
    test_transfer(TOKEN_IN, 0);
    dev.poll(false, probe);
    try std.testing.expectEqual(bit_rate, probe.serial().?.line_coding.bit_rate.native());
}

test "USBFS in place: an idle DTR fall writes no endpoint and keeps the bus" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try fs_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const out_ep = probe.bulk().out;
    const open = serial.session().generation;
    try std.testing.expect(dev.st(@fromBackingInt(out_ep), .out).rx_armed);
    const rx_before = EP_Regs[out_ep].UEP_RX_CTRL.read();
    const tx_before = EP_Regs[probe.bulk().in].UEP_TX_CTRL.read();
    const lens = fs_data_t_lens();

    test_data_ctrl_writes = 0;
    fs_setup(&dev, &probe, t.line_state(false));
    try std.testing.expectEqual(0, test_data_ctrl_writes);
    try std.testing.expectEqual(lens, fs_data_t_lens());
    try std.testing.expectEqual(rx_before, EP_Regs[out_ep].UEP_RX_CTRL.read());
    try std.testing.expectEqual(tx_before, EP_Regs[probe.bulk().in].UEP_TX_CTRL.read());
    try fs_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.closed, serial.session().phase);
    try std.testing.expect(serial.session().generation != open);
    try std.testing.expect(serial.session().tx_idle);
}

test "USBFS in place: a DTR fall with a data or ZLP IN armed detaches" {
    const t = usb_detach.testing;
    for ([_]bool{ false, true }) |zlp| {
        var dev: InPlaceDevice = undefined;
        var probe: t.Probe = .{};
        try fs_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const in_ep = probe.bulk().in;
        if (zlp) {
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

        usb_detach.test_now_us = 1000;
        fs_setup_only(&dev, &probe, t.line_state(false));
        try fs_expect_stopped(&dev);
        try std.testing.expect(probe.serial() == null);

        // The old packet's completion is never served: not during the hold, and the
        // fresh init consumes the latch.
        const buffers = probe.buffers;
        test_transfer(TOKEN_IN, in_ep);
        dev.poll(false, &probe);
        usb_detach.test_now_us = 1000 + usb_detach.min_hold_us + 1;
        dev.poll(false, &probe);
        try std.testing.expectEqual(buffers, probe.buffers);
        try std.testing.expect(dev.interface.live());
    }
}

test "USBFS in place: a DTR fall with a reported data or ZLP OUT unread rearms it at the same toggle" {
    const t = usb_detach.testing;
    for ([_][]const u8{ "old out", "" }) |old| {
        var dev: InPlaceDevice = undefined;
        var probe: t.Probe = .{};
        try fs_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const out_ep = probe.bulk().out;
        fs_out(&dev, &probe, out_ep, old);
        const reported = EP_Regs[out_ep].UEP_RX_CTRL.read();
        try std.testing.expectEqual(RES_NAK, reported.RES);
        try std.testing.expect(!dev.st(@fromBackingInt(out_ep), .out).rx_armed);

        test_data_ctrl_writes = 0;
        fs_setup(&dev, &probe, t.line_state(false));
        try fs_expect_attached(&dev);
        try std.testing.expectEqual(t.Phase.closed, serial.session().phase);
        // One listen, at the toggle the reported packet left.
        try std.testing.expectEqual(1, test_data_ctrl_writes);
        const armed = EP_Regs[out_ep].UEP_RX_CTRL.read();
        try std.testing.expectEqual(RES_ACK, armed.RES);
        try std.testing.expectEqual(reported.TOG, armed.TOG);
        try std.testing.expect(dev.st(@fromBackingInt(out_ep), .out).rx_armed);
        try std.testing.expectEqual(0, dev.st(@fromBackingInt(out_ep), .out).rx_last_len);

        // A later OUT in Closed is drained, and the endpoint listens again.
        const buffers = probe.buffers;
        fs_out(&dev, &probe, out_ep, "late");
        try std.testing.expectEqual(buffers + 1, probe.buffers);
        try std.testing.expectEqual(RES_ACK, EP_Regs[out_ep].UEP_RX_CTRL.read().RES);

        // The next session reads only its own data.
        fs_setup(&dev, &probe, t.line_state(true));
        try fs_expect_attached(&dev);
        fs_out(&dev, &probe, out_ep, "new");
        var rx: [64]u8 = undefined;
        var n = serial.read(&rx);
        n += serial.read(rx[n..]);
        try std.testing.expectEqualStrings("new", rx[0..n]);
    }
}

test "USBFS in place: an old OUT served before a rise from Closed is drained, and the next is delivered once" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try fs_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const out_ep = probe.bulk().out;
    fs_setup(&dev, &probe, t.line_state(false));
    const tog = EP_Regs[out_ep].UEP_RX_CTRL.read().TOG;

    // The old OUT's TRANSFER latched before the rise's SETUP: the poll serves it first.
    fs_out(&dev, &probe, out_ep, "old");
    const advanced = EP_Regs[out_ep].UEP_RX_CTRL.read().TOG;
    try std.testing.expect(advanced != tog);
    fs_setup(&dev, &probe, t.line_state(true));
    try fs_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.open, serial.session().phase);
    try std.testing.expectEqual(advanced, EP_Regs[out_ep].UEP_RX_CTRL.read().TOG);
    try std.testing.expectEqual(0, serial.available());

    const buffers = probe.buffers;
    fs_out(&dev, &probe, out_ep, "new");
    try std.testing.expectEqual(buffers + 1, probe.buffers);
    var rx: [64]u8 = undefined;
    var n = serial.read(&rx);
    n += serial.read(rx[n..]);
    try std.testing.expectEqualStrings("new", rx[0..n]);
    try std.testing.expectEqual(0, serial.read(&rx));
}

/// The read of INT_FG, counted from the fall's SETUP callback, before which a bus reset
/// latches.
var fs_reset_read: u32 = 0;

fn fs_arm_reset_read() void {
    test_poll_regs.R8_USB_INT_FG.before_read = .{ .nth = fs_reset_read, .action = fs_latch_reset };
}

test "USBFS in place: a bus reset at either retirement returns Unavailable and writes nothing after it" {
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
        try fs_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const in_ep = probe.bulk().in;
        if (case.reported_out) fs_out(&dev, &probe, probe.bulk().out, "old");
        const tx_before = EP_Regs[in_ep].UEP_TX_CTRL.read();

        fs_reset_read = case.nth;
        probe.before_setup = fs_arm_reset_read;
        test_data_ctrl_writes = 0;
        fs_setup_only(&dev, &probe, t.line_state(false));
        probe.before_setup = null;
        try std.testing.expect(test_poll_regs.R8_USB_INT_FG.before_read == null);
        try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
        try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
        try std.testing.expectEqual(case.writes, test_data_ctrl_writes);
        try std.testing.expectEqual(tx_before, EP_Regs[in_ep].UEP_TX_CTRL.read());
        try std.testing.expect(dev.detached == null);

        // The next poll's reset branch retires the runtime.
        const resets = probe.resets;
        dev.poll(false, &probe);
        try std.testing.expectEqual(resets + 1, probe.resets);
        try std.testing.expect(probe.serial() == null);
        try fs_expect_attached(&dev);
    }

    // The OUT call reads the latch after its arm, not only the IN call after it.
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try fs_open_in_place(&dev, &probe);
    const out_ep = probe.bulk().out;
    fs_out(&dev, &probe, out_ep, "old");
    test_poll_regs.R8_USB_INT_FG.before_read = .{ .nth = 2, .action = fs_latch_reset };
    try std.testing.expectError(error.Unavailable, dev.interface.ep_retire(.out(@fromBackingInt(out_ep)), 64));
    try std.testing.expectEqual(RES_ACK, EP_Regs[out_ep].UEP_RX_CTRL.read().RES);
}

test "USBFS in place: a rise from Closed after writes while Closed does not detach" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try fs_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;
    fs_setup(&dev, &probe, t.line_state(false));
    try std.testing.expectEqual(7, serial.write("dropped"));
    try std.testing.expect(serial.flush());
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);

    fs_setup(&dev, &probe, t.line_state(true));
    try fs_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.open, serial.session().phase);
    try std.testing.expectEqual(5, serial.write("fresh"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqualStrings("fresh", dev.st(@fromBackingInt(in_ep), .in).buf[0..5]);
}

test "USBFS without the in-place selection detaches at the first retirement of an idle fall" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{ .retire_in_place = false });
    var dev: Device = undefined;
    dev.init();
    var probe: t.Probe = .{};
    fs_enumerate(&dev, &probe);
    fs_setup(&dev, &probe, t.line_state(true));
    const out_ep = probe.bulk().out;
    const rx_before = EP_Regs[out_ep].UEP_RX_CTRL.read();

    test_data_ctrl_writes = 0;
    fs_setup_only(&dev, &probe, t.line_state(false));
    try fs_expect_stopped(&dev);
    try std.testing.expectEqual(0, test_data_ctrl_writes);
    try std.testing.expectEqual(rx_before, EP_Regs[out_ep].UEP_RX_CTRL.read());
}

test "USBFS in place: a fall of one CDC function leaves the other's armed IN untouched" {
    const t = usb_detach.testing;
    const Device = InPlaceDevice;
    var dev: Device = undefined;
    dev.init();
    var probe: t.TwoProbe = .{};
    fs_enumerate(&dev, &probe);
    const a = t.bulk_of(probe.function("serial").?);
    const b = t.bulk_of(probe.function("second").?);
    fs_setup(&dev, &probe, t.line_state_at(a.interface, true));
    fs_setup(&dev, &probe, t.line_state_at(b.interface, true));
    const second = probe.function("second").?;
    try std.testing.expectEqual(3, second.write("B's"));
    try std.testing.expect(second.flush());
    const b_tx = EP_Regs[b.in].UEP_TX_CTRL.read();
    try std.testing.expectEqual(RES_ACK, b_tx.RES);

    test_data_ctrl_writes = 0;
    fs_setup(&dev, &probe, t.line_state_at(a.interface, false));
    try fs_expect_attached(&dev);
    try std.testing.expectEqual(0, test_data_ctrl_writes);
    try std.testing.expectEqual(t.Phase.closed, probe.function("serial").?.session().phase);
    try std.testing.expectEqual(t.Phase.open, second.session().phase);
    try std.testing.expectEqual(b_tx, EP_Regs[b.in].UEP_TX_CTRL.read());
    try std.testing.expectEqual(3, EP_Regs[b.in].UEP_T_LEN.raw);
    try std.testing.expect(dev.st(@fromBackingInt(b.in), .in).tx_busy);
}

test "USBFS in place: a touch closed in place and a close with output in flight are both counted" {
    const t = usb_detach.testing;
    var dev: InPlaceDevice = undefined;
    var probe: t.Probe = .{};
    try fs_open_in_place(&dev, &probe);
    try fs_set_bit_rate(&dev, &probe, usb.drivers.CDC.touch_bit_rate);

    fs_setup(&dev, &probe, t.line_state(false));
    try fs_expect_attached(&dev);
    const serial = probe.serial().?;
    try std.testing.expectEqual(usb.drivers.CDC.Closes{ .count = 1, .touches = 1 }, serial.closes());

    fs_setup(&dev, &probe, t.line_state(true));
    try std.testing.expectEqual(3, serial.write("out"));
    try std.testing.expect(serial.flush());
    usb_detach.test_now_us = 1000;
    fs_setup_only(&dev, &probe, t.line_state(false));
    try fs_expect_stopped(&dev);

    usb_detach.test_now_us = 1000 + usb_detach.min_hold_us + 1;
    dev.poll(false, &probe);
    fs_enumerate(&dev, &probe);
    try std.testing.expectEqual(usb.drivers.CDC.Closes{ .count = 2, .touches = 2 }, probe.serial().?.closes());
}
