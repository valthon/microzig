//! USB device implementation
//!
//! References:
//! * RP2XXX HAL (port/raspberrypi/rp2xxx/src/hal/usb.zig)
//! * https://github.com/nrf-rs/nrf-usbd

const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.usb_dev);
// The default Zig test runner fails any test that emits an error log. The host
// deliberately injects DMA timeouts and checks the same quarantine and callbacks.
const log_dma_fault = if (builtin.is_test) log.warn else log.err;
const microzig = @import("microzig");
const cpu = microzig.cpu;
const ble_enabled = microzig.options.hal.ble;
const peripherals = microzig.chip.peripherals;
const power_regs = peripherals.POWER;
const usb = microzig.core.usb;
const time = microzig.hal.time;

const errata = @import("./usbd/errata.zig");
const ep0 = @import("./usbd/ep0.zig");
const DMA = @import("./usbd/dma.zig");
const out_flow = @import("./usbd/out_flow.zig");

test {
    _ = errata;
    _ = ep0;
    _ = DMA;
    _ = out_flow;
}

const suspend_io = if (builtin.is_test) @import("usbd/suspend_test_io.zig") else struct {
    fn read_power() @TypeOf(peripherals.POWER.USBREGSTATUS.read()) {
        return peripherals.POWER.USBREGSTATUS.read();
    }

    fn read_sof() bool {
        return peripherals.USBD.EVENTS_SOF.raw != 0;
    }

    fn clear_sof() void {
        peripherals.USBD.EVENTS_SOF.write_raw(0);
    }

    fn enable_sof(enabled: bool) void {
        if (enabled)
            peripherals.USBD.INTENSET.write(.{ .SOF = .Enabled })
        else
            peripherals.USBD.INTENCLR.write(.{ .SOF = .Enabled });
    }

    fn drive_resume() void {
        // nRF52840 PS v1.1 §6.35.7.3, Remote wakeup.
        peripherals.USBD.DPDMVALUE.write(.{ .STATE = .Resume });
        peripherals.USBD.TASKS_DPDMDRIVE.write(.{ .TASKS_DPDMDRIVE = .Trigger });
    }

    fn read_notification_causes() u32 {
        return peripherals.USBD.EVENTCAUSE.raw;
    }

    fn start_dma(dir: usb.types.Dir, i: u4) void {
        switch (dir) {
            .in => peripherals.USBD.TASKS_STARTEPIN[i].write_raw(1),
            .out => peripherals.USBD.TASKS_STARTEPOUT[i].write_raw(1),
        }
    }

    const enable_counter = cpu.dwt_cycle_counter.enable;
    const cycles = cpu.dwt_cycle_counter.read;
};

// +++++++++++++++++++++++++++++++++++++++++++++++++
// Code
// +++++++++++++++++++++++++++++++++++++++++++++++++

const MAX_PACKET_SIZE = 64;
const NUM_EP = 8;

/// How many times `wait_easydma` reads the end event before it gives up.
///
/// This bounds a wait on a peripheral that has stopped answering; it is not a timing figure.
/// The product specification gives no duration for an EasyDMA transfer: it says only that
/// ENDEPIN[n] / ENDEPOUT[n] "indicate that the entire buffer has been consumed" (nRF52840 PS,
/// USBD, "EasyDMA"). A transfer here copies at most `MAX_PACKET_SIZE` bytes between RAM and
/// the peripheral. One turn of the loop is a volatile load, a compare and a branch, so no
/// fewer than three cycles of the 64 MHz core clock, and 2^20 turns are never less than
/// 49 ms: orders of magnitude more than a 64 byte copy, and still a bounded stall. Counted
/// in turns and not in time because the HAL's clock (`time.zig`) only runs once the
/// application has started the RTC.
const EASYDMA_WAIT_TURNS: u32 = 1 << 20;

/// How many times `leave_low_power` reads EVENTCAUSE for USBWUALLOWED before failing. Like `EASYDMA_WAIT_TURNS` a bound, not a timing figure: the product
/// specification says that the bit is set "upon writing the ForceNormal in register
/// LOWPOWER" (nRF52840 PS v1.1, 6.35.7.3) and gives no duration. `poll` never waits this
/// out: it does not call `leave_low_power`.
const WAKE_WAIT_TURNS: u32 = 1 << 20;

// EVENTCAUSE (nRF52840 PS v1.1, 6.35.13.25); every bit is cleared by writing 1 to it.
const CAUSE_SUSPEND: u32 = 1 << 8;
const CAUSE_RESUME: u32 = 1 << 9;
const CAUSE_USBWUALLOWED: u32 = 1 << 10;
const CAUSE_READY: u32 = 1 << 11;
const suspend_causes = CAUSE_SUSPEND | CAUSE_RESUME;
const BusState = enum { awake, suspended, waking };

// CLOCK's HFCLKSTAT (nRF52840 PS v1.1, 5.4.3.17): SRC = Xtal in bit 0, STATE = Running in
// bit 16.
const HFCLK_XTAL_RUNNING: u32 = 1 << 16 | 1 << 0;

const PowerState = union(enum) {
    detached,
    enabling,
    waiting_pwrrdy,
    connected,
};

// USB 2.0 §7.1.7.3 and Table 7-13 give 2.5 us as the maximum TDDIS. Two
// HAL RTC ticks guarantee a full 32.768 kHz period even if the first read
// lands just before a tick (nRF52840 PS v1.8, RTC, "Prescaler").
const DETACH_HOLD_TICKS = 2;

const DetachHold = union(enum) {
    none,
    waiting_for_disable,
    off_since: u24,
};

const EP_Config = struct {
    max_packet_size: u16 = MAX_PACKET_SIZE,
};

/// In a non-BLE image the application starts the high frequency crystal oscillator before `poll`,
/// with `clocks.hfxo.start()`, and keeps it running: "The USBD will not be able to respond
/// to USB traffic unless HFXO is enabled and stable" (nRF52840 PS v1.1, 6.35.7.1). The
/// same section allows it to be stopped "during the USB suspend, while the USB pull-up is
/// disconnected, or when VBUS is not present", and "software must explicitly enable it at
/// any other time". This HAL neither starts nor stops it (nrfx_usbd.c of nrfx v3.9.0 does
/// not touch the oscillator either); it logs a warning if the oscillator is not running
/// when it connects the pull-up.
/// Keep the HAL's time RTC running for the disconnect interval: RTC0, which the default HAL
/// initialization starts, or RTC1 in a BLE image, which `Ble.init` starts. Poll waits for it to
/// advance before the first enable as well as after VBUS loss.
pub const USBD = struct {
    const Self = @This();

    power: PowerState = .detached,
    detach_hold: DetachHold = .waiting_for_disable,
    configuration_generation: u32 = 0,
    /// A timed-out DMA still owns its buffer and anomaly 199 workaround. Only a system
    /// reset may recover this instance; no further peripheral tasks or buffer reuse.
    dma: DMA = .{},

    bufs_in: [NUM_EP][MAX_PACKET_SIZE]u8 align(4) = @splat(@splat(0)),
    bufs_out: [NUM_EP][MAX_PACKET_SIZE]u8 align(4) = @splat(@splat(0)),
    eps_in: [NUM_EP]EP_Config = @splat(.{}),
    eps_out: [NUM_EP]EP_Config = @splat(.{}),
    /// Where the control transfer on endpoint 0 stands.
    control: ep0.Control = .{},
    /// The length of the packet of a control write's data stage that `poll` copied into
    /// `bufs_out[0]` and told the controller of.
    control_out_len: u32 = 0,
    /// Data OUT packets are copied before notifying the driver, just like EP0.
    out_len: [NUM_EP]u32 = @splat(0),
    /// A packet was handed to data IN endpoint n and the host has not taken it yet.
    in_busy: [NUM_EP]bool = @splat(false),
    /// Accepted into bufs_in, but not loaded because waking timed out.
    in_pending: [NUM_EP]?usb.types.PacketLength = @splat(null),
    /// The bus is suspended and the peripheral has been put in its low power mode (see
    /// `enter_low_power`). Tasks and the registers of 6.35.12 are then out of reach. `poll`
    /// clears it when it sees the host on the bus again.
    low_power: bool = false,
    bus_state: BusState = .awake,
    /// The data endpoints `ep_open` was called for since the last SETUP packet, bit n for
    /// endpoint n. After a SET_CONFIGURATION these are the endpoints of the configuration
    /// the host selected, and all others are disabled (see `poll`).
    opened_in: u8 = 0,
    opened_out: u8 = 0,
    /// Which packets on the data OUT endpoints the controller may be told of.
    out: out_flow.Flow = .{},

    interface: usb.DeviceInterface,

    pub const device_capabilities: usb.DeviceCapabilities = .{
        .max_supported_bcd_usb = .v1_10,
        .max_packet_size0 = MAX_PACKET_SIZE,
        .max_packet_size = MAX_PACKET_SIZE,
        .supports_remote_wakeup = true,
        .default_vendor = .{ .id = 0x1209, .str = "pid.codes" },
        .default_product = .{ .id = 0x0001, .str = "nRF5x test device" },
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
        .ep_set_stall = ep_set_stall,
        .set_address = set_address,
        .signal_resume = signal_resume,
        // The data stage of a control write goes to the controller (see `poll`).
        .control_out_data = true,
    };

    /// Mask and clear the USBD interrupt in the NVIC: a bootloader may leave it enabled.
    /// An application using the USBD interrupt enables it after `init`.
    ///
    /// Nothing here touches USBPULLUP, EPINEN or EPOUTEN. They are among the registers that
    /// "cannot be accessed" while the peripheral "is not enabled (using the ENABLE register)
    /// and ready (signalled by the READY bit in EVENTCAUSE after a USBEVENT event)"
    /// (nRF52840 PS v1.1, 6.35.12), and it is disabled here. `poll` writes them when READY
    /// has come.
    /// In a BLE image, hold an MPSL HFXO request for the lifetime of the driver.
    pub fn init() if (ble_enabled) error{HfclkUnavailable}!Self else Self {
        if (ble_enabled) microzig.hal.ble.hfclk_request() catch return error.HfclkUnavailable;
        // The EasyDMA registers, against the register table (nRF52840 PS v1.1, 6.35.13). A
        // buffer pointer written anywhere else leaves the endpoint's real PTR as it was
        // found, and a transfer then copies to or from wherever that points. Host tests
        // run on a mock register block with its own layout.
        comptime if (!builtin.is_test) {
            const Regs = @TypeOf(peripherals.USBD.*);
            std.debug.assert(@offsetOf(Regs, "EPIN") == 0x600);
            std.debug.assert(@offsetOf(Regs, "ISOIN") == 0x6A0);
            std.debug.assert(@offsetOf(Regs, "EPOUT") == 0x700);
            std.debug.assert(@offsetOf(Regs, "ISOOUT") == 0x7A0);
            std.debug.assert(@sizeOf(@TypeOf(peripherals.USBD.EPIN[0])) == 0x14);
            std.debug.assert(@sizeOf(@TypeOf(peripherals.USBD.EPOUT[0])) == 0x14);
        };

        cpu.interrupt.disable(.USBD);
        peripherals.USBD.ENABLE.write_raw(0);
        peripherals.USBD.EVENTCAUSE.write_raw(0xFFFFFFFF); // W1C all
        peripherals.USBD.EPSTATUS.write_raw(0xFFFFFFFF); // W1C all
        peripherals.USBD.EPDATASTATUS.write_raw(0xFFFFFFFF); // W1C all
        peripherals.USBD.EVENTS_USBRESET.write_raw(0);
        peripherals.USBD.EVENTS_EP0SETUP.write_raw(0);
        peripherals.USBD.EVENTS_EP0DATADONE.write_raw(0);
        peripherals.USBD.EVENTS_EPDATA.write_raw(0);
        peripherals.USBD.EVENTS_USBEVENT.write_raw(0);
        for (0..8) |i| {
            peripherals.USBD.EVENTS_ENDEPIN[i].write_raw(0);
            peripherals.USBD.EVENTS_ENDEPOUT[i].write_raw(0);
            peripherals.USBD.EPIN[i].PTR.write_raw(0);
            peripherals.USBD.EPIN[i].MAXCNT.write_raw(0);
            peripherals.USBD.EPOUT[i].PTR.write_raw(0);
            peripherals.USBD.EPOUT[i].MAXCNT.write_raw(0);
        }
        cpu.interrupt.clear_pending(.USBD);
        return .{
            .interface = .{ .vtable = &vtable },
        };
    }

    /// The pull-up is active and USB service has no latched EasyDMA fault.
    /// Check the controller separately for an active configuration.
    pub fn is_connected(self: *const Self) bool {
        return self.power == .connected and !self.dma.faulted;
    }

    /// Identifies the current endpoint lifetime. It changes on bus reset,
    /// detach, or when the controller closes the old configuration.
    pub fn get_configuration_generation(self: *const Self) u32 {
        return self.configuration_generation;
    }

    /// Run from foreground only: control OUT and controller callbacks perform synchronous
    /// EasyDMA and may wait up to EASYDMA_WAIT_TURNS (wake waits are bounded too).
    /// Calls from an ISR leave all events pending and do no work. If using the USBD IRQ
    /// to notify foreground, its handler must mask the IRQ and signal the main loop;
    /// foreground calls poll before re-enabling the IRQ. Poll regularly for power changes.
    /// Leave POWER.EVENTS_USBREMOVED pending for this poll to consume.
    pub fn poll(self: *Self, controller: anytype) void {
        comptime usb.validate_controller(@TypeOf(controller));
        if (cpu.executing_isr()) return;

        const vbus_lost = self.reconcile_vbus_loss(controller);
        if (self.dma.faulted) {
            // Retire startup ownership without disabling a peripheral that may still own DMA.
            if (self.power == .enabling) self.transition_power(.detached);
            // After a detach `bus_state` is already awake, and this reads nothing.
            self.reconcile(controller, self.quarantine_target());
            return;
        }

        switch (self.power) {
            .detached => {
                switch (self.detach_hold) {
                    .none => {},
                    .waiting_for_disable => {
                        if (peripherals.USBD.ENABLE.raw != 0) return;
                        self.detach_hold = .{ .off_since = time.get_rtc_ticks() };
                        return;
                    },
                    .off_since => |start| {
                        if (time.get_rtc_ticks() -% start < DETACH_HOLD_TICKS) return;
                        self.detach_hold = .none;
                    },
                }
                // ENABLE reads back as enabled until teardown completes (§6.35.13.41).
                if (vbus_lost or peripherals.USBD.ENABLE.raw != 0) return;
                peripherals.USBD.EVENTCAUSE.write_raw(CAUSE_READY); // W1C
                // The host mock has no silicon-specific errata registers.
                if (!builtin.is_test) errata.pre_enable();
                if (builtin.is_test) testing.after_register_access(.enable_prepared);
                if (self.reconcile_vbus_loss(controller)) {
                    // No enable was issued, so undo the pre-enable writes.
                    complete_enable_workaround();
                    return;
                }
                peripherals.USBD.ENABLE.write_raw(1);
                self.transition_power(.enabling);
            },
            .enabling => {
                if (peripherals.USBD.EVENTCAUSE.raw & CAUSE_READY != 0) {
                    // Drop a SUSPEND or RESUME latched by the previous attachment too.
                    peripherals.USBD.EVENTCAUSE.write_raw(CAUSE_READY | suspend_causes); // W1C
                    peripherals.USBD.EVENTS_USBEVENT.write_raw(0);
                    self.transition_power(.waiting_pwrrdy);
                    // Enabled and ready: from here on the registers of 6.35.12 can be
                    // accessed. The pull-up stays off until the regulator is ready, and
                    // only endpoint 0 is enabled, whatever was left in the registers by
                    // an earlier connection or by the program that ran before this one.
                    peripherals.USBD.USBPULLUP.write_raw(0);
                    peripherals.USBD.EVENTS_USBRESET.write_raw(0);
                    self.reset();
                }
            },
            .waiting_pwrrdy => {
                if (power_regs.USBREGSTATUS.read().OUTPUTRDY == .Ready) {
                    if (builtin.is_test) testing.after_register_access(.regulator_ready_read);
                    // The host is about to talk to a device that cannot answer.
                    if (!ble_enabled and peripherals.CLOCK.HFCLKSTAT.raw & HFCLK_XTAL_RUNNING != HFCLK_XTAL_RUNNING)
                        log.warn("the crystal oscillator (HFXO) is not running: start it before USB", .{});
                    if (self.reconcile_vbus_loss(controller)) return;
                    peripherals.USBD.USBPULLUP.write_raw(1);
                    self.transition_power(.connected);
                }
            },
            .connected => {
                var early_resume = false;
                var reset_dispatched = false;
                defer self.finish_poll(controller, early_resume, reset_dispatched);

                // In low power mode nothing below may be done: the SETUP registers, tasks
                // and the endpoint registers cannot be accessed "when USBD is in low power
                // mode while the USB bus is suspended" (nRF52840 PS v1.1, 6.35.12). The
                // events and EVENTCAUSE are not on that list, and they say when the host
                // is back.
                //
                // Nothing is written to bring the peripheral back then, and nothing is
                // waited for, because nrfx v3.9.0 does neither (drivers/src/nrfx_usbd.c).
                // Its handlers for RESUME and for a bus reset only note that the bus is no
                // longer suspended (`ev_usbevent_handler`, lines 1253-1261, and
                // `ev_usbreset_handler`, 885-895), and its handler for a SETUP packet reads
                // the SETUP registers as at any other time (`ev_setup_handler`,
                // 1200-1208). It writes ForceNormal in two places only: for a remote
                // wake-up (`nrfx_usbd_wakeup_req`, 1921), and when the host resumed while
                // LowPower was being written (`nrfx_usbd_suspend`, 1899-1902; see
                // `enter_low_power`). That the peripheral is back in normal mode by itself
                // once the host is on the bus is concluded from that code, and from the
                // words "while the USB bus is suspended" above. Two sentences read the
                // other way. The product specification
                // says of the value ForceNormal of LOWPOWER: "Software must write this value
                // to exit low power mode and before performing a remote wake-up"
                // (6.35.13.50). nrfx's header says of the write that the event "will be
                // generated and then the USBD registers can be accessed" (hal/nrf_usbd.h,
                // lines 1023-1025, on `nrf_usbd_lowpower_disable`).
                //
                // Hardware evidence settles the host-initiated case here. On a Seeed XIAO
                // nRF52840 (S140 7.3.0, Adafruit UF2 bootloader 0.6.1) running a CDC
                // loopback on Windows, a version of this code that wrote ForceNormal and
                // waited for USBWUALLOWED on host activity did not enumerate ("Unknown
                // USB Device (Device Descriptor Request Failed)"); this nrfx-style code
                // enumerates and passes the loopback. A missing USBWUALLOWED after the
                // hardware already left low power on bus activity is a possible
                // mechanism, not an observed one.
                //
                // USBEVENT is cleared here because the return below comes before the place
                // where it is cleared otherwise. A driver's write during the suspend leaves
                // it set (the ForceNormal of `leave_low_power` raises it), so a USBD IRQ
                // handler that signals foreground would be notified repeatedly for as
                // long as the bus is suspended. It is cleared
                // before the bus is looked at, so that a RESUME that comes after the look
                // raises it again.
                if (self.low_power) {
                    peripherals.USBD.EVENTS_USBEVENT.write_raw(0);
                    if (!bus_active()) return;
                    self.low_power = false;
                    early_resume = true;
                    self.reconcile(controller, .awake);
                }

                // Bus reset
                if (peripherals.USBD.EVENTS_USBRESET.raw != 0) {
                    peripherals.USBD.EVENTS_USBRESET.write_raw(0);

                    self.reset();
                    self.configuration_generation +%= 1;
                    peripherals.USBD.EVENTS_USBEVENT.write_raw(0);
                    peripherals.USBD.EVENTCAUSE.write_raw(suspend_causes); // W1C
                    reset_dispatched = true;
                    self.reconcile(controller, .awake);
                    controller.on_bus_reset(&self.interface);
                    return;
                }

                // SETUP packet captured by hardware
                if (peripherals.USBD.EVENTS_EP0SETUP.raw != 0) {
                    // The host is active even if a newer SETUP or a reset supersedes this
                    // one below, so report the resume before reading the snapshot.
                    if (self.bus_state != .awake) {
                        early_resume = true;
                        self.reconcile(controller, .awake);
                    }
                    peripherals.USBD.EVENTS_EP0SETUP.write_raw(0);
                    // Aborted control transfer: drop stale DATADONE so it can't
                    // trigger on_buffer for the next transfer.
                    peripherals.USBD.EVENTS_EP0DATADONE.write_raw(0);

                    const setup: usb.types.SetupPacket = .{
                        .request_type = @bitCast(@as(u8, @intCast(peripherals.USBD.BMREQUESTTYPE.raw))),
                        .request = @intCast(peripherals.USBD.BREQUEST.raw),
                        .value = .from(@as(u16, @intCast(peripherals.USBD.WVALUEH.raw)) << 8 | @as(u16, @intCast(peripherals.USBD.WVALUEL.raw))),
                        .index = .from(@as(u16, @intCast(peripherals.USBD.WINDEXH.raw)) << 8 | @as(u16, @intCast(peripherals.USBD.WINDEXL.raw))),
                        .length = .from(@as(u16, @intCast(peripherals.USBD.WLENGTHH.raw)) << 8 | @as(u16, @intCast(peripherals.USBD.WLENGTHL.raw))),
                    };
                    if (builtin.is_test) testing.after_register_access(.setup_snapshot);
                    // A newer SETUP can replace those registers while we read them.
                    if (ep0_superseded()) return;
                    self.control.setup(.{
                        .request_type = @bitCast(setup.request_type),
                        .request = setup.request,
                        .length = setup.length.native(),
                    });
                    self.opened_in = 0;
                    self.opened_out = 0;
                    controller.on_setup_req(&self.interface, &setup);
                    // Leave the event for the reset path and skip the old reply and completions.
                    if (self.dma.faulted or peripherals.USBD.EVENTS_USBRESET.raw != 0) return;
                    // The controller answers a request before it returns, or not at all.
                    self.ep0_trigger(self.control.setup_handled());

                    // The host selected a configuration, or none (value 0). The controller
                    // opened the endpoints of the one it selected and has no word for those
                    // of the one before, so they are closed here: an endpoint that stays
                    // enabled goes on answering the host, with the packet it still holds or
                    // with an ACK for one nobody will read, in a configuration that does
                    // not have it. nrfx offers its users `nrfx_usbd_ep_disable` for the
                    // same.
                    if (self.control.configured()) {
                        peripherals.USBD.EPINEN.write_raw(0x01 | @as(u32, self.opened_in));
                        peripherals.USBD.EPOUTEN.write_raw(0x01 | @as(u32, self.opened_out));
                        // Nor does a closed endpoint report the packet it was holding.
                        for (1..NUM_EP) |i| {
                            if (self.opened_in >> @intCast(i) & 1 == 0) {
                                self.in_busy[i] = false;
                                self.in_pending[i] = null;
                            }
                            if (self.opened_out >> @intCast(i) & 1 == 0) self.out.forget(@intCast(i));
                        }
                    }
                }

                // Publish any resume already visible before dispatching completions.
                // A deferred completion by itself is not evidence of host activity.
                if (self.bus_state != .awake) {
                    const saw_sof = suspend_io.read_sof();
                    if (saw_sof) suspend_io.clear_sof();
                    if (saw_sof or (self.bus_state == .suspended and
                        peripherals.USBD.EVENTCAUSE.raw & CAUSE_RESUME != 0))
                    {
                        early_resume = true;
                        self.reconcile(controller, .awake);
                    }
                }
                // A wake timeout left these packets in HAL RAM. Host activity above has
                // restored register access; load them before reporting any completions.
                for (1..NUM_EP) |i| {
                    if (self.in_pending[i]) |len| {
                        if (!self.load_in(@intCast(i), len)) return;
                        self.in_pending[i] = null;
                    }
                }

                // EP0 data-phase completions
                //
                // Leave a superseded completion for the next poll to discard with
                // SETUP or reset. Check again before issuing a task or notifying core.
                if (peripherals.USBD.EVENTS_EP0DATADONE.raw != 0 and !ep0_superseded()) {
                    peripherals.USBD.EVENTS_EP0DATADONE.write_raw(0);
                    switch (self.control.direction) {
                        .in => {
                            // The host has taken a packet of a control read. After the last
                            // one the status stage is started here, by the task and not by
                            // the shortcut EP0DATADONE -> EP0STATUS (see `ep0.Control.in_done`).
                            self.ep0_trigger(self.control.in_done());
                            if (ep0_superseded()) return;
                            controller.on_buffer(&self.interface, .in(.ep0));
                            if (self.dma.faulted) return;
                        },
                        // A packet of a control write's data stage is in the endpoint.
                        // Outside a data stage nothing let a packet in, so none is taken.
                        //
                        // The packet is taken out before anything else may follow: "The
                        // software can then either prepare to receive the next data
                        // transaction [...] or initiate the status stage through the
                        // EP0STATUS task" once ENDEPOUT[0] has come (nRF52840 PS v1.1,
                        // 6.35.9.2). If the copy does not end, USBD is quarantined and
                        // the controller hears nothing: a packet it were told of and then
                        // could not read would look to it like an empty one, which ends
                        // the data stage and goes to the driver.
                        .out => if (self.control.out_data_stage()) {
                            if (self.easydma_out(0)) |size| {
                                // SETUP or reset can latch while the DMA caller
                                // restores the USBD IRQ after checking END.
                                if (ep0_superseded()) return;
                                if (self.control.deliver) {
                                    // The controller listened for it. It reads the packet
                                    // (`ep_readv`) and asks for the next one or for the
                                    // status stage; if it does neither, the request is
                                    // stalled.
                                    self.control_out_len = size;
                                    self.control.out_arrived();
                                    controller.on_buffer(&self.interface, .out(.ep0));
                                    if (self.dma.faulted) return;
                                    self.ep0_trigger(self.control.out_handled());
                                } else {
                                    // The controller accepted the request unseen and is
                                    // not told of its data.
                                    self.ep0_trigger(self.control.out_packet(@intCast(size), self.eps_out[0].max_packet_size));
                                }
                            } else {
                                if (self.dma.faulted) {
                                    log_dma_fault("EP0: EasyDMA timeout, system reset required", .{});
                                    self.ep0_trigger(self.control.out_failed());
                                }
                                return;
                            }
                        },
                    }
                }

                // Data-endpoint completions
                if (peripherals.USBD.EVENTS_EPDATA.raw != 0) {
                    peripherals.USBD.EVENTS_EPDATA.write_raw(0);
                    const status = peripherals.USBD.EPDATASTATUS.raw;
                    peripherals.USBD.EPDATASTATUS.write_raw(status); // W1C handled bits
                    // Calling on_buffer() for each set bit
                    // IN endpoints (bits 1-7)
                    var status_in = status >> 1;
                    inline for (1..8) |i| {
                        if (status_in == 0) break;
                        // Only a packet this HAL is waiting on is reported. A bit for an
                        // endpoint that is not busy belongs to a packet that was loaded
                        // before the endpoint was opened again (see `ep_open`), and the
                        // driver that owns the endpoint now never wrote it.
                        if (status_in & 1 == 1 and self.in_busy[i]) {
                            self.in_busy[i] = false;
                            controller.on_buffer(&self.interface, .in(@fromBackingInt(i)));
                            if (self.dma.faulted) return;
                        }
                        status_in >>= 1;
                    }
                    // OUT endpoints (bits 17-23): the packet is noted, and reported below.
                    var status_out = status >> 17;
                    for (1..8) |i| {
                        if (status_out == 0) break;
                        if (status_out & 1 == 1) self.out.arrived(@intCast(i));
                        status_out >>= 1;
                    }
                }

                // A received packet is reported when the driver listens, which may be long
                // after it arrived (see out_flow.zig), so this is looked at on every call.
                inline for (1..8) |i| {
                    if (self.out.waiting[i] and self.out.listening[i]) {
                        self.out_len[i] = self.easydma_out(i) orelse return;
                        std.debug.assert(self.out.report(i));
                        controller.on_buffer(&self.interface, .out(@fromBackingInt(i)));
                        if (self.dma.faulted) return;
                    }
                }
                return;
            },
        }
        self.reconcile(controller, .awake);
    }

    fn reconcile(self: *Self, controller: anytype, target: BusState) void {
        const previous = self.bus_state;
        self.bus_state = target;
        if (previous == target) return;
        switch (target) {
            .awake => {
                suspend_io.enable_sof(false);
                if (@hasDecl(@TypeOf(controller.*), "on_resume")) controller.on_resume(&self.interface);
            },
            .suspended => {
                suspend_io.clear_sof();
                self.enter_low_power();
                if (@hasDecl(@TypeOf(controller.*), "on_suspend")) controller.on_suspend(&self.interface);
            },
            .waking => unreachable,
        }
    }

    fn quarantine_target(self: *const Self) BusState {
        if (self.bus_state == .awake) return .awake;
        const host = peripherals.USBD.EVENTS_USBRESET.raw != 0 or
            peripherals.USBD.EVENTS_EP0SETUP.raw != 0 or
            (!self.low_power and suspend_io.read_sof());
        if (host or (self.bus_state == .suspended and
            peripherals.USBD.EVENTCAUSE.raw & CAUSE_RESUME != 0)) return .awake;
        return self.bus_state;
    }

    fn finish_poll(self: *Self, controller: anytype, early_resume: bool, reset_dispatched: bool) void {
        if (self.dma.faulted) {
            self.reconcile(controller, self.quarantine_target());
            return;
        }
        // A reset that latched after its check (the SETUP branch returns for it) is
        // handled by the next poll's reset branch, which drops the suspend causes with it.
        if (reset_dispatched or self.low_power or peripherals.USBD.EVENTS_USBRESET.raw != 0) {
            self.reconcile(controller, self.bus_state);
            return;
        }

        // Clear the IRQ latch first so a cause arriving after the sample raises it again.
        peripherals.USBD.EVENTS_USBEVENT.write_raw(0);
        const causes = peripherals.USBD.EVENTCAUSE.raw;
        if (causes != 0) peripherals.USBD.EVENTCAUSE.write_raw(causes); // W1C
        const saw_suspend = causes & CAUSE_SUSPEND != 0;
        const saw_resume = causes & CAUSE_RESUME != 0;
        const saw_sof = self.bus_state != .awake and suspend_io.read_sof();
        if (saw_sof) suspend_io.clear_sof();

        const target: BusState = switch (self.bus_state) {
            .awake => if (saw_suspend and !(saw_resume or early_resume)) .suspended else .awake,
            .suspended => if (saw_resume or saw_sof) .awake else .suspended,
            .waking => if (saw_sof) .awake else if (saw_suspend and !saw_resume) .suspended else .waking,
        };

        if (saw_suspend and target == .awake) force_normal();
        if (target == .suspended) {
            switch (self.bus_state) {
                .awake => {},
                .suspended => if (saw_suspend) self.enter_low_power(),
                .waking => {
                    self.bus_state = .suspended;
                    self.enter_low_power();
                },
            }
        }
        self.reconcile(controller, target);
    }

    fn signal_resume(itf: *usb.DeviceInterface) usb.RemoteWakeupError!void {
        const self: *Self = @fieldParentPtr("interface", itf);
        if (self.dma.faulted) return error.Timeout;
        if (self.bus_state != .suspended or suspend_io.read_power().VBUSDETECT == .NoVbus)
            return error.NotSuspended;

        suspend_io.enable_counter() catch return error.Timeout;
        try wait_cycles(1);

        defer notify_pending_causes();
        if (self.low_power and !self.leave_low_power()) {
            if (suspend_io.read_power().VBUSDETECT == .NoVbus or bus_active())
                return error.NotSuspended;
            return error.Timeout;
        }

        // Drop a latch from an earlier episode. Live SOFs re-latch during the guard.
        suspend_io.clear_sof();
        suspend_io.enable_sof(true);
        // USB 2.0 Table 7-14 (T_WTRSM). Design assumes 64 MHz with a 10% fast-clock
        // allowance for both waits. H6 in docs/design/usb-device.md checks the timing.
        try wait_cycles(352_000); // 5.5 ms at 64 MHz
        if (resume_refused()) return error.NotSuspended;

        self.bus_state = .waking;
        peripherals.USBD.EVENTCAUSE.write_raw(CAUSE_SUSPEND); // W1C
        suspend_io.drive_resume();
        // nRF52840 PS v1.1 §6.35.7.3 and mdk/nrf52840_bitfields.h (DPDMVALUE).
        const drive_wait = wait_cycles(384_000); // 6 ms for the preset drive, with clock margin
        // Even on timeout the read bound has consumed at least 384,000 core cycles.
        peripherals.USBD.EVENTCAUSE.write_raw(CAUSE_RESUME); // W1C
        return drive_wait;
    }

    fn resume_refused() bool {
        return suspend_io.read_power().VBUSDETECT == .NoVbus or bus_active() or suspend_io.read_sof();
    }

    fn wait_cycles(count: u32) error{Timeout}!void {
        const start = suspend_io.cycles();
        // A live counter advances by at least one cycle per read.
        for (0..count) |_| {
            if (suspend_io.cycles() -% start >= count) return;
        }
        return error.Timeout;
    }

    fn notify_pending_causes() void {
        peripherals.USBD.EVENTS_USBEVENT.write_raw(0);
        const causes = suspend_io.read_notification_causes();
        if (causes & (suspend_causes | CAUSE_USBWUALLOWED) != 0)
            cpu.interrupt.set_pending(.USBD);
    }

    /// USBREMOVED records a voltage drop even when VBUS is already back
    /// (nRF52840 PS v1.8, §§5.3.2 and 6.35.4). Retire the old attachment
    /// before advancing power-up on a subsequent poll.
    fn reconcile_vbus_loss(self: *Self, controller: anytype) bool {
        const vbus_present = suspend_io.read_power().VBUSDETECT == .VbusPresent;
        const removed = power_regs.EVENTS_USBREMOVED.raw != 0;
        if (removed) power_regs.EVENTS_USBREMOVED.write_raw(0);
        if (!removed and vbus_present) return false;
        if (self.power != .detached) {
            // Detach is not a resume: publish awake silently, before `on_bus_reset`
            // (and core's resume through it) can call back into this port.
            suspend_io.enable_sof(false);
            self.bus_state = .awake;
            // A timed-out DMA still owns its buffers and the peripheral.
            if (!self.dma.faulted) {
                self.teardown();
                self.detach_hold = .waiting_for_disable;
            }
            self.transition_power(.detached);
            self.reset_endpoint_state();
            self.interface.halted = .{};
            self.interface.opened = .{};
            self.interface.isochronous = .{};
            self.configuration_generation +%= 1;
            // DeviceInterface calls from this notification are inert while detached
            // (nRF52840 PS v1.8, §6.35.12).
            controller.on_bus_reset(&self.interface);
        }
        return true;
    }

    fn complete_enable_workaround() void {
        if (builtin.is_test) {
            testing.after_register_access(.enable_workaround_completed);
        } else {
            errata.post_enable();
        }
    }

    fn transition_power(self: *Self, next: PowerState) void {
        // State .enabling owns the startup workaround until READY or abort.
        if (self.power == .enabling) complete_enable_workaround();
        self.power = next;
    }

    fn endpoints_ready(self: *const Self) bool {
        return switch (self.power) {
            .detached, .enabling => false,
            .waiting_pwrrdy, .connected => true,
        };
    }

    fn teardown(self: *Self) void {
        if (self.low_power) {
            // USBPULLUP cannot be accessed in low power mode either (6.35.12), so it is
            // left alone and disabling the peripheral has to take the pull-up off the bus.
            // LOWPOWER is written back to its reset value: the specification does not say
            // that ENABLE resets it, and a peripheral that came up in low power mode at
            // the next connection would be out of reach.
            peripherals.USBD.LOWPOWER.write_raw(0);
            self.low_power = false;
        } else {
            // USBPULLUP cannot be accessed before READY (nRF52840 PS v1.1, 6.35.12).
            switch (self.power) {
                .detached, .enabling => {},
                .waiting_pwrrdy, .connected => peripherals.USBD.USBPULLUP.write_raw(0),
            }
        }
        peripherals.USBD.ENABLE.write_raw(0);
    }

    /// The host is on the bus again, or was while the peripheral went to low power mode:
    /// "If the host resumes bus activity with or without a RESUME condition (in other
    /// words: bus activity is defined as any non-J state), the USBD peripheral will generate
    /// a USBEVENT event, with RESUME bit set in register EVENTCAUSE" (nRF52840 PS v1.1,
    /// 6.35.7.2). A bus reset or a SETUP packet that shows without the bit is taken for
    /// the same.
    ///
    /// Anomaly 211, "Device remains in SUSPEND too long when host resumes a bus activity
    /// (sending SOF packets) without a RESUME condition" (the title in nrfx_usbd.c, lines
    /// 89-90), is not worked around. nrfx v3.9.0 lists it for the nRF52820, for the
    /// nRF52833 and for every nRF52840 but the one whose variant word (0x10000134) reads 0
    /// (`nrf52_errata_211` in mdk/nrf52_erratas.h), so also for current silicon, and has
    /// its workaround off by default (`NRFX_USBD_USE_WORKAROUND_FOR_ANOMALY_211`, line 91).
    /// That workaround keeps the register write of anomaly 187 in place for as long as the
    /// peripheral is enabled (`nrfx_usbd_enable`, 1740-1783) instead of ending it at READY,
    /// as `errata.post_enable` does here. A host that resumes in that way may thus find the
    /// device late.
    fn bus_active() bool {
        return peripherals.USBD.EVENTCAUSE.raw & CAUSE_RESUME != 0 or
            peripherals.USBD.EVENTS_USBRESET.raw != 0 or
            peripherals.USBD.EVENTS_EP0SETUP.raw != 0;
    }

    /// The bus is suspended: "In order to reduce idle current of USBD, the software must
    /// explicitly place the USBD in low power mode through writing LowPower to register
    /// LOWPOWER" (nRF52840 PS v1.1, 6.35.7.1), "after DMA and software have finished
    /// interacting with the USB peripheral" (6.35.13.50). No EasyDMA transfer is running
    /// where this is called: each one is waited for where it is started.
    ///
    /// The checks for a host that resumed in the meantime, before and after the write, are
    /// those of nrfx's `nrfx_usbd_suspend` (v3.9.0, nrfx_usbd.c lines 1889-1912), and so is
    /// what follows the second: ForceNormal is written back, and nothing is waited for.
    /// The high frequency crystal oscillator is left running; an application that stops it
    /// for the suspend has to start it again before the host resumes.
    fn enter_low_power(self: *Self) void {
        if (self.dma.faulted) return;
        if (peripherals.USBD.EVENTCAUSE.raw & CAUSE_RESUME != 0) return;
        peripherals.USBD.LOWPOWER.write_raw(1);
        _ = peripherals.USBD.LOWPOWER.raw; // read back, as nrfx's `nrf_usbd_lowpower_enable`
        if (peripherals.USBD.EVENTCAUSE.raw & CAUSE_RESUME != 0) {
            force_normal();
            return;
        }
        suspend_io.enable_sof(false);
        self.low_power = true;
    }

    /// Writes ForceNormal to LOWPOWER and waits for nothing, which is what nrfx does when
    /// the host resumed while it wrote LowPower (`nrfx_usbd_suspend`, v3.9.0, nrfx_usbd.c
    /// lines 1899-1902). The USBWUALLOWED that answers the write is cleared by the next
    /// `poll`.
    fn force_normal() void {
        peripherals.USBD.LOWPOWER.write_raw(0);
        _ = peripherals.USBD.LOWPOWER.raw; // read back, as nrfx's `nrf_usbd_lowpower_disable`
    }

    /// ForceNormal must establish readiness before accessing the restricted registers or
    /// starting DMA (nRF52840 PS v1.1, 6.35.7.3, 6.35.12 and 6.35.13.25).
    /// A timeout retains the conservative software low-power state and returns failure;
    /// callers may retry, but must not touch those registers or start a transfer.
    fn leave_low_power(self: *Self) bool {
        errata.pre_wakeup();
        defer errata.post_wakeup();
        // A bit left by an earlier ForceNormal must not end this wait.
        peripherals.USBD.EVENTCAUSE.write_raw(CAUSE_USBWUALLOWED); // W1C
        force_normal();
        var turns: u32 = 0;
        while (turns < WAKE_WAIT_TURNS) : (turns += 1) {
            if (peripherals.USBD.EVENTCAUSE.raw & CAUSE_USBWUALLOWED != 0) {
                peripherals.USBD.EVENTCAUSE.write_raw(CAUSE_USBWUALLOWED); // W1C
                self.low_power = false;
                return true;
            }
        }
        log.warn("USBWUALLOWED did not come after leaving low power mode", .{});
        return false;
    }

    fn reset(self: *Self) void {
        peripherals.USBD.EPDATASTATUS.write_raw(0xFFFFFFFF); // W1C all
        peripherals.USBD.EPSTATUS.write_raw(0xFFFFFFFF); // W1C all
        peripherals.USBD.EVENTS_EP0SETUP.write_raw(0);
        peripherals.USBD.EVENTS_EP0DATADONE.write_raw(0);
        peripherals.USBD.EVENTS_EPDATA.write_raw(0);
        peripherals.USBD.SHORTS.write(.{ .EP0DATADONE_EP0STATUS = .Disabled });
        peripherals.USBD.EPINEN.write_raw(0x01); // only EP0 IN
        peripherals.USBD.EPOUTEN.write_raw(0x01); // only EP0 OUT

        for (1..NUM_EP) |i| {
            // NOTE: Data endpoints are automatically disabled on reset
            peripherals.USBD.EPIN[i].PTR.write_raw(0);
            peripherals.USBD.EPIN[i].MAXCNT.write_raw(0);
            peripherals.USBD.EPOUT[i].PTR.write_raw(0);
            peripherals.USBD.EPOUT[i].MAXCNT.write_raw(0);

            // When first enabled, bulk/interrupt endpoints
            // will return NAK until 0 is written to SIZE.EPOUT[n]
            peripherals.USBD.SIZE.EPOUT[i].write_raw(0);
        }

        self.reset_endpoint_state();
    }

    fn reset_endpoint_state(self: *Self) void {
        self.eps_in = @splat(.{});
        self.eps_out = @splat(.{});
        self.control = .{};
        self.control_out_len = 0;
        self.out_len = @splat(0);
        self.in_busy = @splat(false);
        self.in_pending = @splat(null);
        self.opened_in = 0;
        self.opened_out = 0;
        self.out = .{};
    }

    /// Busy-waits for the EasyDMA transfer just started on an endpoint to end, and clears
    /// its end event. Returns false if the event did not come within `EASYDMA_WAIT_TURNS`.
    ///
    /// The wait is here at all because "only a single EasyDMA transfer can take place in
    /// USBD at any time" and the next one may not be started before this one's end event
    /// (nRF52840 PS, USBD, "EasyDMA").
    fn wait_easydma(dir: usb.types.Dir, i: u4) bool {
        var turns: u32 = 0;
        while (turns < EASYDMA_WAIT_TURNS) : (turns += 1) {
            const ended = switch (dir) {
                .in => peripherals.USBD.EVENTS_ENDEPIN[i].raw,
                .out => peripherals.USBD.EVENTS_ENDEPOUT[i].raw,
            };
            if (ended != 0) {
                switch (dir) {
                    .in => peripherals.USBD.EVENTS_ENDEPIN[i].write_raw(0),
                    .out => peripherals.USBD.EVENTS_ENDEPOUT[i].write_raw(0),
                }
                return true;
            }
        }
        return false;
    }

    /// Runs the EasyDMA transfer that PTR and MAXCNT of an endpoint describe: starts it and
    /// waits for it to end. Returns false on timeout or if a new SETUP or reset
    /// supersedes the EP0 transfer. Every transfer of this HAL is started here.
    ///
    /// nRF52840 Revision 3 Errata, anomaly 199, Workaround: clear only after DMA
    /// completion. nRF52840 PS v1.1, USBD, "EasyDMA" allows one transfer at a time.
    /// On timeout quarantine the instance, its buffers and the workaround until system
    /// reset. Returning an error must not make a possibly active DMA's buffer reusable.
    fn run_easydma(self: *Self, dir: usb.types.Dir, i: u4) bool {
        var io: DMA_IO = .{ .dir = dir, .i = i };
        if (!self.dma.run(&io) or io.skipped) return false;
        // A task that was issued owns EasyDMA through END, even if the transfer
        // is now stale. Leave the event for poll and drop the obsolete result.
        return i != 0 or !ep0_superseded();
    }

    const DMA_IO = struct {
        dir: usb.types.Dir,
        i: u4,
        skipped: bool = false,

        pub fn begin(_: *@This()) void {
            errata.dma_begin();
            if (builtin.is_test) testing.after_register_access(.dma_begin);
        }
        pub fn start(io: *@This()) void {
            // Check after the anomaly 199 pre-DMA write as well as PTR, MAXCNT
            // and the END clear. STARTEPIN0 captures that buffer for USB traffic
            // (nRF52840 PS v1.8, §6.35.9.1 and §6.35.13.1).
            if (io.i == 0) {
                io.skipped = !switch (io.dir) {
                    .in => ep0_task(&peripherals.USBD.TASKS_STARTEPIN[0]),
                    .out => ep0_task(&peripherals.USBD.TASKS_STARTEPOUT[0]),
                };
                return;
            }
            suspend_io.start_dma(io.dir, io.i);
        }
        pub fn wait(io: *@This()) bool {
            // With no task issued there is no END to wait for. The workaround
            // can be cleared immediately because no DMA owns the channel.
            return io.skipped or wait_easydma(io.dir, io.i);
        }
        pub fn end(_: *@This()) void {
            errata.dma_end();
            if (builtin.is_test) testing.after_register_access(.dma_end);
        }
    };

    /// Mask the USBD notification IRQ while manipulating endpoint ownership. Foreground
    /// callers restore its previous enable state; the ISR only signals foreground work.
    fn usbd_interrupt_off() void {
        cpu.interrupt.disable(.USBD);
        // The barriers CMSIS's `__NVIC_DisableIRQ` puts after the same write.
        cpu.dsb();
        cpu.isb();
    }

    inline fn ep0_superseded() bool {
        // Catch SETUP that arrives during the first reset read, and reset
        // that arrives during the SETUP read. Either latch vetoes the action.
        return ep0_reset_pending() or ep0_setup_pending() or ep0_reset_pending();
    }

    inline fn ep0_setup_pending() bool {
        const pending = peripherals.USBD.EVENTS_EP0SETUP.raw != 0;
        if (builtin.is_test) testing.after_register_access(.setup_read);
        return pending;
    }

    inline fn ep0_reset_pending() bool {
        const pending = peripherals.USBD.EVENTS_USBRESET.raw != 0;
        if (builtin.is_test) testing.after_register_access(.reset_read);
        return pending;
    }

    /// Like TinyUSB's nrf5x DCD (ep0_superseded and dma_dispatch_isr), give a
    /// latched SETUP priority over an old EP0 action. Only foreground clears the
    /// event here, so there is no deferred action for a prior software generation.
    /// Select the task before the checks and read USBRESET last. nRF52840 PS
    /// v1.8 (§6.35.9 and §6.35.13.1, .3, .5–.7, .10, .19) specifies separate
    /// event and task registers and describes no atomic check-and-trigger.
    /// Either event can still latch between its final read and the task write.
    inline fn ep0_task(task: anytype) bool {
        if (ep0_superseded()) return false;
        task.write_raw(1);
        if (builtin.is_test) testing.after_register_access(.ep0_task_write);
        return true;
    }

    fn ep0_trigger(self: *Self, action: ep0.Action) void {
        if (self.dma.faulted) return;
        switch (action) {
            .none => {},
            .rcvout => _ = ep0_task(&peripherals.USBD.TASKS_EP0RCVOUT),
            .status => _ = ep0_task(&peripherals.USBD.TASKS_EP0STATUS),
            .stall => _ = ep0_task(&peripherals.USBD.TASKS_EP0STALL),
        }
    }

    /// Copies the packet that OUT endpoint `i` holds into `bufs_out[i]` and returns its
    /// length, or null if the copy could not run, EasyDMA timed out, or the EP0 transfer
    /// was superseded.
    ///
    /// A driver may come for a packet after the bus was suspended. The peripheral is then
    /// woken for the copy, without a word to the host, and put back afterwards.
    fn easydma_out(self: *Self, i: u4) ?u32 {
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) {
            cpu.interrupt.enable(.USBD);
            if (builtin.is_test) testing.after_register_access(.out_irq_restored);
        };
        usbd_interrupt_off();

        // Neither SIZE.EPOUT[n] nor the task can be reached in low power mode (6.35.12).
        const was_low_power = self.low_power;
        if (was_low_power and !self.leave_low_power()) return null;
        defer if (was_low_power) self.enter_low_power();

        const scratch_buf = &self.bufs_out[i];
        // SIZE.EPOUT[n] is a 7-bit field and can read up to 127; the buffer EasyDMA copies
        // into holds one 64-byte packet.
        const size: u32 = @min(peripherals.USBD.SIZE.EPOUT[i].raw, scratch_buf.len);

        // Prepare DMA transfer
        peripherals.USBD.EPOUT[i].PTR.write_raw(@intFromPtr(scratch_buf));
        peripherals.USBD.EPOUT[i].MAXCNT.write_raw(size);

        // An end event left by a transfer that was given up on must not end this wait.
        peripherals.USBD.EVENTS_ENDEPOUT[i].write_raw(0);
        return if (self.run_easydma(.out, i)) size else null;
    }

    /// The length of the packet of a control write's data stage that `poll` told the
    /// controller of, which is in `bufs_out[0]`. Null if there is none, or if it was taken
    /// before: a packet is handed out once. Nothing is copied here, so nothing can fail:
    /// `poll` took the packet out of the endpoint before it reported it.
    fn ep0_take(self: *Self) ?u32 {
        if (!self.control.out_take()) return null;
        self.control.out_read(@intCast(self.control_out_len), self.eps_out[0].max_packet_size);
        return self.control_out_len;
    }

    fn ep_writev(
        itf: *usb.DeviceInterface,
        ep_num: usb.types.Endpoint.Num,
        data: []const []const u8,
    ) usb.types.PacketLength {
        const self: *Self = @fieldParentPtr("interface", itf);
        if (!self.endpoints_ready()) return 0;
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted) return 0;
        // A pending reset/reconfiguration invalidates the caller's endpoint state.
        // nRF52840 PS v1.1, USBD, "Bulk and interrupt transactions":
        // a bus reset disables the data endpoints.
        if (peripherals.USBD.EVENTS_USBRESET.raw != 0) return 0;

        log.debug("ep_writev {t}: ({} bytes) {X} ({s})", .{ ep_num, data[0].len, data[0], data[0] });

        // A zero-length write to EP0 accepts the request, with one exception: while a control
        // read still owes the host bytes of wLength, it is a packet of the data stage.
        // The controller sends one after a reply that ends on a full packet, to tell the host
        // that there is no more. That one goes out below like any other EP0 IN packet, with
        // MAXCNT 0, and being short it ends the data stage. TASKS_EP0STATUS instead would
        // leave the host's next IN token without the packet it is waiting for.
        //
        // Accepting a request starts its status stage, unless it is a control write whose
        // data the host has yet to send: then the data stage is let through, and `poll`
        // starts the status stage when the data has been taken (see `ep0.Control.ack`).
        //
        // On a data endpoint a zero-length write is a zero-length packet, which ends a
        // transfer whose last packet was full (USB 2.0, 5.8.3). It is loaded below with
        // MAXCNT 0 and reported through `on_buffer` when the host has taken it, like any
        // other packet. Its return value is 0 either way: a caller cannot tell from it
        // whether the packet was taken or the endpoint was busy.
        if (ep_num == .ep0 and data[0].len == 0 and !self.control.in_data_stage()) {
            // A packet the controller was told of and did not read is passed over.
            _ = self.ep0_take();
            self.ep0_trigger(self.control.ack());
            return 0;
        }

        const i = @backingInt(ep_num);

        // A data endpoint holds one packet until the host takes it (EPDATA, reported through
        // EPDATASTATUS in `poll`). Starting another EasyDMA transfer before that would
        // rewrite the packet the host may be reading, so the caller is told that nothing
        // was taken. EP0 is exempt: a new SETUP makes whatever it still held obsolete.
        if (ep_num != .ep0 and self.in_busy[i]) {
            log.warn("ep_writev {t}: the previous packet has not been sent", .{ep_num});
            return 0;
        }

        const scratch = &self.bufs_in[i];
        const scratch_cap = @min(self.eps_in[i].max_packet_size, scratch.len);
        var scratch_slice: []align(1) u8 = scratch[0..scratch_cap];

        for (data) |src| {
            const len = @min(src.len, scratch_slice.len);
            @memcpy(scratch_slice[0..len], src[0..len]);
            scratch_slice = scratch_slice[len..];
        }

        const len: usb.types.PacketLength = @intCast(scratch_cap - scratch_slice.len);

        // A driver may write while the bus is suspended. The task that starts the copy
        // cannot be triggered in low power mode (6.35.12), so the peripheral is woken for
        // it, without a word to the host, and put back afterwards; the host finds the
        // packet when it resumes. Refusing the packet instead would break what drivers
        // rely on, that an idle endpoint takes a packet whole.
        const was_low_power = self.low_power;
        if (was_low_power and !self.leave_low_power()) {
            if (ep_num == .ep0) return 0;
            // Idle IN must accept a whole packet (DeviceInterface.ep_open). Keep
            // ownership in HAL RAM until poll can load it after host activity.
            self.in_pending[i] = len;
            self.in_busy[i] = true;
            return len;
        }
        defer if (was_low_power) self.enter_low_power();
        if (peripherals.USBD.EVENTS_USBRESET.raw != 0) return 0;
        if (ep_num != .ep0 and peripherals.USBD.EPINEN.raw &
            (@as(u32, 1) << @backingInt(ep_num)) == 0) return 0;
        if (!self.load_in(i, len)) return 0;

        if (ep_num == .ep0) {
            // A packet of a control read's data stage is in the endpoint; only now is it
            // counted, so that one that could not be loaded is not taken for an answer.
            // Every data stage ends on a packet that `in_packet` takes for the last: a
            // short one, the last byte of wLength, or the zero-length packet the controller
            // adds after a reply that is shorter than wLength and ends on a full packet.
            // When the host has acknowledged that one, `poll` starts the status stage. It
            // cannot run between the copy and this call: the USBD interrupt is still off.
            //
            // Nothing starts the status stage while a packet waits for the host. Until the
            // software has prepared the next stage the peripheral answers NAK (nRF52840 PS
            // v1.1, 6.35.9), and the specification offers no way to withdraw a packet or to
            // tell that the host has moved on; a host that gives up sends its next SETUP
            // packet, which ends the transfer.
            self.control.in_packet(len, self.eps_in[0].max_packet_size);
        }

        return len;
    }

    fn load_in(self: *Self, i: u4, len: usb.types.PacketLength) bool {
        // Prepare DMA transfer
        peripherals.USBD.EPIN[i].PTR.write_raw(@intFromPtr(&self.bufs_in[i]));
        peripherals.USBD.EPIN[i].MAXCNT.write_raw(len);

        // An end event left by a transfer that was given up on must not end this wait.
        peripherals.USBD.EVENTS_ENDEPIN[i].write_raw(0);
        // ep_open disarmed the preceding packet before releasing ownership. Clear any
        // latched completion before publishing this packet (EPDATASTATUS is W1C;
        // nRF52840 PS v1.1, USBD, EPDATASTATUS).
        if (i != 0) peripherals.USBD.EPDATASTATUS.write_raw(@as(u32, 1) << i);
        // Busy from before the transfer starts: the host can take the packet as soon as it
        // is in the endpoint. Publish ownership before starting the task; foreground
        // `poll` will clear it when it observes the host's completion.
        if (i != 0) self.in_busy[i] = true;
        if (!self.run_easydma(.in, i)) {
            if (self.dma.faulted) log_dma_fault("USBD EasyDMA timeout: system reset required", .{});
            return false;
        }

        return true;
    }

    fn ep_readv(
        itf: *usb.DeviceInterface,
        ep_num: usb.types.Endpoint.Num,
        data: []const []u8,
    ) usb.types.PacketLength {
        const self: *Self = @fieldParentPtr("interface", itf);
        if (!self.endpoints_ready()) return 0;

        var total_len: usize = data[0].len;
        for (data[1..]) |d| total_len += d.len;
        log.debug("ep_readv {t}: ({} bytes)", .{ ep_num, total_len });

        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted) return 0;
        const i = @backingInt(ep_num);
        const scratch_buf = &self.bufs_out[i];
        // On endpoint 0 there is a packet only when `poll` has just reported one.
        const size = if (ep_num == .ep0)
            self.ep0_take() orelse return 0
        else
            self.out_len[i];

        var scratch_slice: []align(1) u8 = scratch_buf[0..size];

        for (data) |dst| {
            const len = @min(dst.len, scratch_slice.len);
            @memcpy(dst[0..len], scratch_slice[0..len]);
            scratch_slice = scratch_slice[len..];
            if (scratch_slice.len == 0)
                return @intCast(size);
        }

        log.warn("discarding rx data on ep {t}, {} bytes received", .{ ep_num, size });
        return @intCast(size - scratch_slice.len);
    }

    /// On a data endpoint this lets `poll` report the next packet, and that is all: the
    /// endpoint takes a packet whenever it is empty (see out_flow.zig).
    fn ep_listen(
        itf: *usb.DeviceInterface,
        ep_num: usb.types.Endpoint.Num,
        len: usb.types.PacketLength,
    ) void {
        const self: *Self = @fieldParentPtr("interface", itf);
        if (!self.endpoints_ready()) return;
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted) return;
        log.debug("ep_listen {t}: ({} bytes)", .{ ep_num, len });

        if (ep_num == .ep0) {
            // The controller wants the next packet of a control write's data stage (see
            // `VTable.control_out_data` in core/usb.zig). One it did not read is passed
            // over; outside such a data stage nothing is let in.
            _ = self.ep0_take();
            self.ep0_trigger(self.control.listen());
            return;
        }
        // A packet that is waiting already raised its event long ago. An application that
        // uses the USBD interrupt to notify foreground would not hear of it until some
        // other event came, so pend that notification using the saved enable state.
        // With the IRQ disabled, foreground polling finds it on the next turn.
        if (self.out.listen(@intCast(@backingInt(ep_num))) and was_enabled)
            cpu.interrupt.set_pending(.USBD);
    }

    // mdk/nrf52840_bitfields.h: USBD_EPSTALL_IO_Pos and USBD_DTOGGLE_IO_Pos
    // share the same position. Both registers put EP at bit 0.
    const endpoint_io_pos = 7;
    // mdk/nrf52840_bitfields.h: USBD_DTOGGLE_VALUE_Pos and USBD_DTOGGLE_VALUE_Data0.
    const dtoggle_data0 = @as(u32, 1) << 8;
    // mdk/nrf52840_bitfields.h: USBD_EPSTALL_STALL_Pos.
    const epstall_stall_pos = 8;
    const epout_halted = 1;

    fn select_endpoint(ep: usb.types.Endpoint) u32 {
        return @as(u32, @backingInt(ep.num)) | (@as(u32, @backingInt(ep.dir)) << endpoint_io_pos);
    }

    fn reset_data_toggle(regs: anytype, ep: usb.types.Endpoint) void {
        // nRF52840 PS, USBD, "Bulk and interrupt transactions". Select the
        // endpoint with Nop first, as nrfx's nrf_usbd_dtoggle_set does.
        const select = select_endpoint(ep);
        regs.DTOGGLE.write_raw(select);
        regs.DTOGGLE.write_raw(select | dtoggle_data0);
    }

    fn write_endpoint_stall(ep: usb.types.Endpoint, stalled: bool) void {
        // nRF52840 PS, USBD, "Bulk and interrupt transactions" (EPSTALL).
        peripherals.USBD.EPSTALL.write_raw(select_endpoint(ep) | (@as(u32, @intFromBool(stalled)) << epstall_stall_pos));
    }

    fn ep_set_stall(itf: *usb.DeviceInterface, ep: usb.types.Endpoint, action: usb.DeviceInterface.StallAction) usb.DeviceInterface.StallError!void {
        const self: *Self = @fieldParentPtr("interface", itf);
        if (!self.endpoints_ready()) return error.Unavailable;
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted or peripherals.USBD.EVENTS_USBRESET.raw != 0)
            return error.Unavailable;

        if (action == .set) {
            // EPSTALL cannot be written in low power mode (nRF52840 PS, USBD, "USB register
            // access limitations"), so wake the peripheral first, as a class write does.
            const was_low_power = self.low_power;
            if (was_low_power and !self.leave_low_power()) return error.Timeout;
            if (peripherals.USBD.EVENTS_USBRESET.raw != 0) return error.Unavailable;
            write_endpoint_stall(ep, true);
            if (was_low_power and !bus_active()) self.enter_low_power();
            return;
        }

        // Host CLEAR_FEATURE arrives in SETUP, after poll has left low power.
        std.debug.assert(!self.low_power);
        if (action == .clear_and_retire_out) {
            std.debug.assert(ep.dir == .out);
            try self.clear_out_halt(ep, peripherals.USBD);
            return;
        }

        const regs = peripherals.USBD;
        const i = @backingInt(ep.num);
        const out_status = @as(u32, 1) << (16 + @as(u5, i));
        if (ep.dir == .out and regs.HALTED.EPOUT[i].raw & epout_halted != 0 and
            !self.out.waiting[i] and regs.EPDATASTATUS.raw & out_status == 0)
        {
            // nRF52840 PS, USBD, "Bulk and interrupt transactions" (SIZE, EPDATASTATUS).
            // Release an empty OUT slot before unstalling, as in nrfx_usbd_ep_stall_clear.
            regs.SIZE.EPOUT[i].write_raw(0);
        }
        reset_data_toggle(regs, ep);
        write_endpoint_stall(ep, false);
    }

    fn clear_out_halt(self: *Self, ep: usb.types.Endpoint, regs: anytype) usb.DeviceInterface.StallError!void {
        const i = @backingInt(ep.num);
        const mask = @as(u32, 1) << i;
        const was_enabled = regs.EPOUTEN.raw & mask != 0;
        // nRF52840 PS, USBD EPOUTEN: a disabled endpoint does not respond to OUT
        // tokens. Hold it disabled even if CLEAR_FEATURE was sent while active.
        try update_out_enable(regs, mask, false);
        // USBD EPDATASTATUS is W1C. Retire only this endpoint's USB and EasyDMA
        // events, leaving the shared EVENTS_EPDATA and the class listen intact.
        regs.EPDATASTATUS.write_raw(mask << 16);
        regs.EVENTS_ENDEPOUT[i].write_raw(0);
        self.out.waiting[i] = false;
        if (regs.EVENTS_USBRESET.raw != 0) return error.Unavailable;
        reset_data_toggle(regs, ep);
        // USBD SIZE.EPOUT[n] releases the local buffer and EPSTALL selects UnStall.
        // Prepare both while disabled so the first accepted OUT can neither observe
        // the old toggle nor have its buffer released by the clear.
        regs.SIZE.EPOUT[i].write_raw(0);
        regs.EPSTALL.write_raw(select_endpoint(ep));
        try update_out_enable(regs, mask, was_enabled);
    }

    fn update_out_enable(regs: anytype, mask: u32, enable: bool) usb.DeviceInterface.StallError!void {
        const current = regs.EPOUTEN.raw;
        if (regs.EVENTS_USBRESET.raw != 0) return error.Unavailable;
        regs.EPOUTEN.write_raw(if (enable) current | mask else current & ~mask);
        if (regs.EVENTS_USBRESET.raw != 0) {
            // nRF52840 PS, USBD "USB reset": reset disables all data endpoints.
            // Restore that state if reset raced the read-modify-write itself.
            regs.EPOUTEN.write_raw(1);
            return error.Unavailable;
        }
    }

    fn ep_open(itf: *usb.DeviceInterface, desc: *const usb.descriptor.Endpoint) void {
        const self: *Self = @fieldParentPtr("interface", itf);
        if (!self.endpoints_ready()) {
            // The core wrapper records the endpoint before calling the port.
            itf.opened.set(desc.endpoint, false);
            itf.isochronous.set(desc.endpoint, false);
            return;
        }
        // Configuration init opens endpoints after poll has left low power for SETUP or reset.
        std.debug.assert(!self.low_power);
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted) return;

        const ep = desc.endpoint;
        const i = @backingInt(ep.num);
        const mask: u32 = @as(u32, 1) << i;

        // The endpoint may have been open in an earlier configuration (see `ep_open` in
        // core/usb.zig), and enabling an endpoint that is already enabled changes nothing,
        // so what that configuration left behind is undone here.
        if (ep.num != .ep0) {
            // Both sides start a configuration at DATA0 (USB 2.0, 9.1.1.5).
            reset_data_toggle(peripherals.USBD, ep);
        }
        switch (ep.dir) {
            .in => {
                // Withdraw the old packet before clearing its completion/ownership.
                if (ep.num != .ep0) errata.disarm_in(@intCast(i));
                self.eps_in[i].max_packet_size = desc.max_packet_size.native();
                self.in_busy[i] = false;
                self.in_pending[i] = null;
                self.opened_in |= @intCast(mask);
                // A packet the earlier configuration sent must not be reported to this one.
                peripherals.USBD.EPDATASTATUS.write_raw(mask); // W1C, EPINn is bit n
                peripherals.USBD.EPINEN.write_raw(peripherals.USBD.EPINEN.raw | mask);
            },
            .out => {
                self.eps_out[i].max_packet_size = desc.max_packet_size.native();
                self.opened_out |= @intCast(mask);
                if (ep.num != .ep0) self.out.forget(@intCast(i));
                peripherals.USBD.EPOUTEN.write_raw(peripherals.USBD.EPOUTEN.raw | mask);
                // Nor one it received and never read. Dropping the report alone would leave
                // the endpoint answering NAK for good: "a NAK is returned until the software
                // writes any value to register SIZE.EPOUT[n]" (nRF52840 PS, USBD, "Bulk and
                // interrupt OUT transaction"). nrfx's `nrfx_usbd_ep_enable` does the same.
                peripherals.USBD.EPDATASTATUS.write_raw(mask << 16); // W1C, EPOUTn is bit 16+n
                if (ep.num != .ep0) peripherals.USBD.SIZE.EPOUT[i].write_raw(0);
            },
        }
        if (ep.num != .ep0) write_endpoint_stall(ep, false);

        const attr = desc.attributes;
        log.debug(
            "ep_open {t} {t}: {{ type: {t}, sync: {t}, usage: {t}, size: {} }}",
            .{ ep.num, ep.dir, attr.transfer_type, attr.synchronisation, attr.usage, desc.max_packet_size.native() },
        );
    }

    fn ep_close_all(itf: *usb.DeviceInterface) void {
        const self: *Self = @fieldParentPtr("interface", itf);
        // VBUS loss already retired the endpoints and recorded the generation.
        // Core calls back here while dropping the runtime after teardown, when
        // endpoint registers are inaccessible (nRF52840 PS v1.8, §6.35.12).
        if (!self.endpoints_ready()) return;
        // The controller is discarding its active runtime, even if EP0 did
        // not recognize the request or the hardware can no longer be used.
        self.configuration_generation +%= 1;
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted) return;
        // nRF52840 PS v1.1, USBD, "Bulk and interrupt transactions": disabled
        // endpoints do not respond. Disarm via the approved nrfx sequence as well.
        peripherals.USBD.EPINEN.write_raw(1);
        peripherals.USBD.EPOUTEN.write_raw(1);
        for (1..NUM_EP) |i| {
            errata.disarm_in(@intCast(i));
            const num: usb.types.Endpoint.Num = @fromBackingInt(@as(u4, @intCast(i)));
            for ([_]usb.types.Endpoint{ .in(num), .out(num) }) |ep| {
                if (itf.halted.contains(ep)) write_endpoint_stall(ep, false);
            }
        }
        peripherals.USBD.EPDATASTATUS.write_raw(0xFFFEFFFE);
        self.in_busy = @splat(false);
        self.in_pending = @splat(null);
        self.out = .{};
    }

    /// No-op: the peripheral handles this. It takes the address from the SET_ADDRESS
    /// transfer, which it also completes without the software (see `ep0.Control.set_address`).
    fn set_address(_: *usb.DeviceInterface, _: u7) void {}
};

pub const testing = if (builtin.is_test) struct {
    /// For a test whose subject is a failed wake, a DMA fault or an attach without HFXO:
    /// the HAL's warning is the expected path, so print only errors until the caller
    /// restores the returned level. The build runner's test server does not reset the
    /// level between tests. Error logs still fail the test.
    pub fn quiet_expected_warnings() std.log.Level {
        const level = std.testing.log_level;
        std.testing.log_level = .err;
        return level;
    }

    pub const RegisterAccess = enum {
        reset_read,
        setup_read,
        dma_begin,
        dma_end,
        setup_snapshot,
        ep0_task_write,
        out_irq_restored,
        enable_prepared,
        enable_workaround_completed,
        regulator_ready_read,
    };
    pub var on_register_access: ?*const fn (RegisterAccess) void = null;

    fn after_register_access(access: RegisterAccess) void {
        if (on_register_access) |notify| notify(access);
    }

    const Ep0Recorder = struct {
        resets: usize = 0,
        last_request: ?u8 = null,
        in_packets: usize = 0,
        out_packets: usize = 0,

        pub fn on_bus_reset(self: *@This(), _: *usb.DeviceInterface) void {
            self.resets += 1;
        }
        pub fn on_setup_req(self: *@This(), _: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
            self.last_request = setup.request;
        }
        pub fn on_buffer(self: *@This(), _: *usb.DeviceInterface, comptime endpoint: usb.types.Endpoint) void {
            if (endpoint.num != .ep0) return;
            switch (endpoint.dir) {
                .in => self.in_packets += 1,
                .out => self.out_packets += 1,
            }
        }
    };

    const cdc_desc = blk: {
        var alloc: usb.DescriptorAllocator = .init(false, &.{});
        break :blk (usb.drivers.CDC{}).driver_info(.{ .max_packet_size0 = 64, .max_packet_size = 64 }, &alloc).descriptor;
    };
    const CDC_Controller = struct {
        cdc: usb.drivers.CDC.Runtime = undefined,
        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
        pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
        pub fn on_buffer(ctl: *@This(), _: *usb.DeviceInterface, comptime ep: usb.types.Endpoint) void {
            if (ep == cdc_desc.ep_out.endpoint) ctl.cdc.on_rx(ep.num);
            if (ep == cdc_desc.ep_in.endpoint) ctl.cdc.on_tx_ready(ep.num);
        }
    };
    pub fn cdc_out_suspend() !void {
        const io = microzig.testing_io;
        io.reset();
        io.dma_ready = true;
        io.out_packet = "pending OUT";
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        var ctl: CDC_Controller = .{};
        var storage: [128]u8 = undefined;
        ctl.cdc.init(.{}, &cdc_desc, &dev.interface, &storage);
        const n = @backingInt(cdc_desc.ep_out.endpoint.num);
        peripherals.USBD.SIZE.EPOUT[n].raw = @intCast(io.out_packet.len);
        dev.out.arrived(n);
        dev.poll(&ctl);
        try std.testing.expect(ctl.cdc.rx_ready.load(.seq_cst));
        // Suspend between notification and CDC's foreground read; no wake answer.
        dev.low_power = true;
        var received: [64]u8 = undefined;
        try std.testing.expectEqual(0, ctl.cdc.read(&received));
        const len = ctl.cdc.read(&received);
        try std.testing.expectEqualSlices(u8, io.out_packet, received[0..len]);
        try std.testing.expect(!dev.dma.faulted);
        try std.testing.expectEqual(0, io.force_normal_writes);
        // The next packet can notify CDC after the host resumes.
        peripherals.USBD.EVENTCAUSE.raw = CAUSE_RESUME;
        dev.out.arrived(n);
        dev.poll(&ctl);
        try std.testing.expect(ctl.cdc.rx_ready.load(.seq_cst));
    }
    pub fn cdc_in_wake_timeout() !void {
        const io = microzig.testing_io;
        const log_level = quiet_expected_warnings();
        defer std.testing.log_level = log_level;
        // A short and a full packet: either is sent whole once the wake succeeds. (The
        // later write of "x" cancels the full packet's ZLP, so no ZLP is checked here.)
        for ([_]usize{ 11, 64 }) |len| {
            io.reset();
            var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .low_power = true };
            var ctl: CDC_Controller = .{};
            var storage: [128]u8 = undefined;
            ctl.cdc.init(.{}, &cdc_desc, &dev.interface, &storage);
            const n = @backingInt(cdc_desc.ep_in.endpoint.num);
            peripherals.USBD.EPINEN.raw = @as(u32, 1) << n;
            const payload: [64]u8 = @splat(0x5a);
            try std.testing.expectEqual(len, ctl.cdc.write(payload[0..len]));
            try std.testing.expect(ctl.cdc.flush());
            try std.testing.expect(dev.in_busy[n]);
            try std.testing.expect(!ctl.cdc.tx_ready.load(.seq_cst));
            try std.testing.expectEqual(0, peripherals.USBD.TASKS_STARTEPIN[n].raw);
            // A second packet cannot overwrite the accepted one while suspended.
            try std.testing.expectEqual(1, ctl.cdc.write("x"));
            try std.testing.expect(!ctl.cdc.flush());
            io.dma_ready = true;
            peripherals.USBD.EVENTCAUSE.raw = CAUSE_RESUME;
            dev.poll(&ctl);
            try std.testing.expectEqualSlices(u8, payload[0..len], io.in_packet[0..io.in_len]);
            try std.testing.expectEqual(@as(?usb.types.PacketLength, null), dev.in_pending[n]);
            peripherals.USBD.EVENTS_EPDATA.raw = 1;
            peripherals.USBD.EPDATASTATUS.raw = @as(u32, 1) << n;
            dev.poll(&ctl);
            try std.testing.expect(ctl.cdc.tx_ready.load(.seq_cst));
            try std.testing.expect(ctl.cdc.flush());
            try std.testing.expectEqualSlices(u8, "x", io.in_packet[0..io.in_len]);
            try std.testing.expect(!dev.dma.faulted);
        }
    }
    pub fn init_interrupt() !void {
        const io = microzig.testing_io;
        io.reset();
        io.irq_enabled = true;
        io.irq_pending = true;
        var dev = USBD.init();
        try std.testing.expect(!io.irq_enabled);
        try std.testing.expect(!io.irq_pending);

        dev.power = .connected;
        dev.out.arrived(1);
        USBD.ep_listen(&dev.interface, .ep1, 64);
        try std.testing.expect(!io.irq_pending);
        try std.testing.expect(!io.irq_enabled);
        try std.testing.expect(dev.out.report(1));
    }
    pub fn late_listen() !void {
        const io = microzig.testing_io;
        io.reset();
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        dev.out.arrived(1);
        io.irq_enabled = true;
        USBD.ep_listen(&dev.interface, .ep1, 64);
        try std.testing.expect(io.irq_pending);
        try std.testing.expect(io.irq_enabled);
        try std.testing.expect(dev.out.report(1));
        io.irq_pending = false;
        io.irq_enabled = false;
        dev.out.arrived(1);
        USBD.ep_listen(&dev.interface, .ep1, 64);
        try std.testing.expect(!io.irq_pending);
        try std.testing.expect(dev.out.report(1));
    }
    pub fn wake_timeout() !void {
        const io = microzig.testing_io;
        const log_level = quiet_expected_warnings();
        defer std.testing.log_level = log_level;
        io.reset();
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .low_power = true };
        // A stale readiness bit must not authorize this wake.
        peripherals.USBD.EVENTCAUSE.raw = CAUSE_USBWUALLOWED;
        try std.testing.expectEqual(null, dev.easydma_out(1));
        try std.testing.expect(dev.low_power);
        try std.testing.expect(!dev.dma.faulted);
        try std.testing.expectEqual(0, peripherals.USBD.EPOUT[1].PTR.raw);
        try std.testing.expectEqual(0, peripherals.USBD.TASKS_STARTEPOUT[1].raw);
        peripherals.USBD.EPINEN.raw = 2;
        try std.testing.expectEqual(6, USBD.ep_writev(&dev.interface, .ep1, &.{"packet"}));
        try std.testing.expect(dev.low_power);
        try std.testing.expect(!dev.dma.faulted);
        try std.testing.expect(dev.in_busy[1]);
        try std.testing.expectEqual(@as(?usb.types.PacketLength, 6), dev.in_pending[1]);
        try std.testing.expectEqual(0, peripherals.USBD.EPIN[1].PTR.raw);
        try std.testing.expectEqual(0, peripherals.USBD.TASKS_STARTEPIN[1].raw);
        // A later successful wake can still establish readiness, without quarantine.
        io.wake_ready = true;
        try std.testing.expect(dev.leave_low_power());
        try std.testing.expect(!dev.low_power);
        try std.testing.expectEqual(0, peripherals.USBD.EVENTCAUSE.raw & CAUSE_USBWUALLOWED);
    }
    pub fn host_activity() !void {
        const io = microzig.testing_io;
        const Controller = struct {
            resets: usize = 0,
            setups: usize = 0,
            pub fn on_bus_reset(ctl: *@This(), _: *usb.DeviceInterface) void {
                ctl.resets += 1;
            }
            pub fn on_setup_req(ctl: *@This(), _: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
                std.debug.assert(setup.request == 0x42);
                ctl.setups += 1;
            }
            pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
        };
        // No USBWUALLOWED is supplied: host activity must clear the software suspend
        // state and dispatch reset/SETUP immediately. Only combined causes write
        // ForceNormal, without waiting for its answer.
        for (0..4) |event| {
            io.reset();
            var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .low_power = true };
            var ctl: Controller = .{};
            switch (event) {
                0 => peripherals.USBD.EVENTCAUSE.raw = CAUSE_RESUME,
                1 => peripherals.USBD.EVENTS_USBRESET.raw = 1,
                2 => {
                    peripherals.USBD.EVENTS_EP0SETUP.raw = 1;
                    peripherals.USBD.BREQUEST.raw = 0x42;
                },
                3 => peripherals.USBD.EVENTCAUSE.raw = CAUSE_SUSPEND | CAUSE_RESUME,
                else => unreachable,
            }
            dev.poll(&ctl);
            try std.testing.expect(!dev.low_power);
            try std.testing.expectEqual(@as(usize, if (event == 3) 1 else 0), io.force_normal_writes);
            try std.testing.expect(!dev.dma.faulted);
            try std.testing.expectEqual(@as(usize, if (event == 1) 1 else 0), ctl.resets);
            try std.testing.expectEqual(@as(usize, if (event == 2) 1 else 0), ctl.setups);
            try std.testing.expectEqual(0, peripherals.USBD.EVENTS_USBRESET.raw);
            try std.testing.expectEqual(0, peripherals.USBD.EVENTS_EP0SETUP.raw);
            try std.testing.expectEqual(0, peripherals.USBD.EVENTCAUSE.raw & CAUSE_USBWUALLOWED);
        }
    }

    pub fn halt_out_clear() !void {
        microzig.testing_io.reset();
        const regs = peripherals.USBD;
        const ep: usb.types.Endpoint = .out(.ep2);
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        dev.interface.opened.set(ep, true);
        regs.EPOUTEN.raw = 0b111;
        _ = dev.out.listen(2);

        // Empty stalled slot, latched packet, and an already observed packet.
        // Also clear an unhalted endpoint with and without a latched packet.
        for (0..5) |scenario| {
            if (scenario < 3) {
                try dev.interface.ep_halt(ep);
                try std.testing.expectEqual(0x102, regs.EPSTALL.raw);
            }
            dev.out.waiting[2] = scenario == 2;
            const other_status = (1 << 17) | (1 << 2);
            regs.EPDATASTATUS.raw = other_status | @as(u32, if (scenario == 1 or scenario == 4) 1 << 18 else 0);
            regs.EVENTS_EPDATA.raw = 1;
            regs.EVENTS_ENDEPOUT[1].raw = 1;
            regs.EVENTS_ENDEPOUT[2].raw = 1;
            regs.SIZE.EPOUT[2].raw = 7;
            regs.DTOGGLE.raw = 0;
            regs.EPSTALL.raw = 0;
            microzig.testing_io.toggle_at_stall_write = 0;
            const stall_writes = microzig.testing_io.stall_writes;
            try USBD.ep_set_stall(&dev.interface, ep, .clear_and_retire_out);
            // Each clear writes DTOGGLE and EPSTALL afresh, halted or not.
            try std.testing.expectEqual(stall_writes + 1, microzig.testing_io.stall_writes);
            try std.testing.expectEqual(0x102, regs.DTOGGLE.raw);
            try std.testing.expectEqual(0x002, regs.EPSTALL.raw);
            try std.testing.expectEqual(0x102, microzig.testing_io.toggle_at_stall_write);
            try std.testing.expectEqual(0, microzig.testing_io.out_size_at_stall_write);
            try std.testing.expectEqual(0b111, regs.EPOUTEN.raw);
            try std.testing.expect(!dev.out.waiting[2]);
            try std.testing.expectEqual(other_status, regs.EPDATASTATUS.raw);
            try std.testing.expectEqual(1, regs.EVENTS_EPDATA.raw);
            try std.testing.expectEqual(1, regs.EVENTS_ENDEPOUT[1].raw);
            try std.testing.expectEqual(0, regs.EVENTS_ENDEPOUT[2].raw);
            try std.testing.expect(dev.out.listening[2]);
            dev.interface.halted.set(ep, false);
        }
    }

    pub fn halt_in_clear() !void {
        microzig.testing_io.reset();
        const regs = peripherals.USBD;
        const ep: usb.types.Endpoint = .in(.ep2);
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        dev.interface.opened.set(ep, true);
        dev.in_busy[2] = true;
        try dev.interface.ep_halt(ep);
        try std.testing.expectEqual(0x182, regs.EPSTALL.raw);

        regs.DTOGGLE.raw = 0x282; // IN EP2, DATA1
        try USBD.ep_set_stall(&dev.interface, ep, .clear);
        try std.testing.expectEqual(0x082, regs.EPSTALL.raw);
        try std.testing.expectEqual(0x182, microzig.testing_io.toggle_at_stall_write); // IN EP2, DATA0
        try std.testing.expect(dev.in_busy[2]);
    }

    pub fn halt_wake() !void {
        const io = microzig.testing_io;
        io.reset();
        const ep: usb.types.Endpoint = .in(.ep1);
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .low_power = true };
        dev.interface.opened.set(ep, true);
        io.wake_ready = true;

        try dev.interface.ep_halt(ep);
        try std.testing.expect(dev.interface.halted.contains(ep));
        try std.testing.expectEqual(1, io.stall_writes);
        try std.testing.expectEqual(1, io.force_normal_writes_at_stall);
        try std.testing.expectEqual(0x181, peripherals.USBD.EPSTALL.raw);
    }

    pub fn halt_wake_timeout() !void {
        const io = microzig.testing_io;
        const log_level = quiet_expected_warnings();
        defer std.testing.log_level = log_level;
        io.reset();
        const ep: usb.types.Endpoint = .in(.ep1);
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .low_power = true };
        dev.interface.opened.set(ep, true);
        dev.in_busy[1] = true; // Already loaded before suspend.

        try std.testing.expectError(error.Timeout, dev.interface.ep_halt(ep));
        try std.testing.expectEqual(1, io.force_normal_writes);
        try std.testing.expect(dev.low_power);
        try std.testing.expect(!dev.interface.halted.contains(ep));
        try std.testing.expectEqual(0, io.stall_writes);

        peripherals.USBD.EVENTCAUSE.raw = CAUSE_RESUME;
        var ctl: CDC_Controller = .{};
        dev.poll(&ctl);
        try std.testing.expect(!dev.low_power);
        try std.testing.expect(dev.in_busy[1]);
        try std.testing.expect(!dev.interface.halted.contains(ep));
        try std.testing.expectEqual(0, io.stall_writes);
    }

    pub fn halt_retirement() !void {
        const io = microzig.testing_io;
        io.reset();
        const regs = peripherals.USBD;
        const ep: usb.types.Endpoint = .out(.ep2);
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        dev.interface.opened.set(ep, true);

        regs.EVENTS_USBRESET.raw = 1;
        try std.testing.expectError(error.Unavailable, dev.interface.ep_halt(ep));
        try std.testing.expectError(error.Unavailable, USBD.ep_set_stall(&dev.interface, ep, .clear));
        try std.testing.expect(!dev.interface.halted.contains(ep));

        regs.EVENTS_USBRESET.raw = 0;
        dev.dma.faulted = true;
        try std.testing.expectError(error.Unavailable, dev.interface.ep_halt(ep));
        try std.testing.expectError(error.Unavailable, USBD.ep_set_stall(&dev.interface, ep, .clear));
        try std.testing.expect(!dev.interface.halted.contains(ep));
        dev.dma.faulted = false;

        dev.low_power = true;
        io.wake_ready = true;
        io.reset_on_wake = true;
        try std.testing.expectError(error.Unavailable, dev.interface.ep_halt(ep));
        try std.testing.expect(!dev.low_power);
        try std.testing.expect(!dev.interface.halted.contains(ep));
        try std.testing.expectEqual(0, io.stall_writes);
        try std.testing.expectEqual(0, regs.DTOGGLE.raw);

        var ctl: CDC_Controller = .{};
        dev.poll(&ctl);
        try std.testing.expectEqual(0, regs.EVENTS_USBRESET.raw);
        try std.testing.expectEqual(0, io.stall_writes);

        try dev.interface.ep_halt(ep);
        USBD.ep_close_all(&dev.interface);
        try std.testing.expectEqual(0, regs.HALTED.EPOUT[2].raw);

        dev.interface.halted.set(ep, true);
        dev.interface.opened.set(ep, true);
        dev.interface.isochronous.set(.in(.ep2), true);
        dev.low_power = true;
        power_regs.EVENTS_USBREMOVED.raw = 1;
        dev.poll(&ctl);
        try std.testing.expectEqual(.detached, dev.power);
        try std.testing.expectError(error.NotOpen, dev.interface.ep_halt(ep));
        try std.testing.expect(!dev.interface.opened.contains(ep));
        try std.testing.expect(!dev.interface.halted.contains(ep));
        try std.testing.expect(!dev.interface.isochronous.contains(.in(.ep2)));
    }

    const ConfigurationController = usb.DeviceController(.{
        .device_triple = .unspecified,
        .bcd_device = .v1_00,
        .serial = "test",
        .device_capabilities = USBD.device_capabilities,
    }, &.{usb.Configuration(
        .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
        .{ .serial = usb.drivers.CDC{} },
    )});

    pub fn configuration_reselection() !void {
        microzig.testing_io.reset();
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        var ctl: ConfigurationController = .init;

        const regs = peripherals.USBD;
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        const drivers = ctl.drivers() orelse return error.ExpectedConfiguration;
        const generation = dev.get_configuration_generation();

        // SET_CONFIGURATION(1) again rebuilds CDC at the same address.
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        try std.testing.expect(ctl.drivers() == drivers);
        try std.testing.expectEqual(generation +% 1, dev.get_configuration_generation());

        // Polling the completed setup again does not count a new change.
        dev.poll(&ctl);
        try std.testing.expectEqual(generation +% 1, dev.get_configuration_generation());

        // Core still replaces CDC for a device-to-host SET_CONFIGURATION.
        // EP0 does not recognize it as a configuration change.
        drivers.serial.tx_end = 1;
        regs.BMREQUESTTYPE.raw = 0x80;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        try std.testing.expect(ctl.drivers() == drivers);
        try std.testing.expectEqual(0, drivers.serial.tx_end);
        try std.testing.expectEqual(generation +% 2, dev.get_configuration_generation());

        const before_reset = dev.get_configuration_generation();
        regs.EVENTS_USBRESET.raw = 1;
        dev.poll(&ctl);
        try std.testing.expect(ctl.drivers() == null);
        try std.testing.expect(dev.get_configuration_generation() != before_reset);
    }

    pub fn foreground_poll() !void {
        const io = microzig.testing_io;
        io.reset();
        const Controller = struct {
            pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
            pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
            pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
        };
        var ctl: Controller = .{};
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        dev.control.setup(.{ .request_type = 0x21, .request = 1, .length = 64 });
        peripherals.USBD.EVENTS_EP0DATADONE.raw = 1;
        peripherals.USBD.SIZE.EPOUT[0].raw = 64;
        io.in_isr = true;
        dev.poll(&ctl);
        try std.testing.expectEqual(1, peripherals.USBD.EVENTS_EP0DATADONE.raw);
        try std.testing.expectEqual(0, peripherals.USBD.TASKS_STARTEPOUT[0].raw);
        try std.testing.expect(!dev.dma.faulted);
        io.in_isr = false;
        io.dma_ready = true;
        dev.poll(&ctl);
        try std.testing.expectEqual(0, peripherals.USBD.EVENTS_EP0DATADONE.raw);
        try std.testing.expectEqual(1, peripherals.USBD.TASKS_STARTEPOUT[0].raw);
        try std.testing.expectEqual(1, peripherals.USBD.TASKS_EP0STATUS.raw);
        try std.testing.expect(!dev.dma.faulted);
    }
} else struct {};

test "Nordic OUT halt clear retires a completion at disable and blocks one during reset" {
    const out_enable = 1 << 2;
    const out_status = 1 << 18;
    const other_status = (1 << 17) | (1 << 2);
    const OutEnable = struct {
        raw: u32,
        complete_at_disable: bool,
        armed_on_enable: bool = false,

        fn write_raw(self: *@This(), value: u32) void {
            if (self.raw & out_enable != 0 and value & out_enable == 0 and self.complete_at_disable) {
                // A transaction acknowledged just as the endpoint was disabled.
                peripherals.USBD.EPDATASTATUS.raw |= out_status;
            }
            if (self.raw & out_enable == 0 and value & out_enable != 0) {
                const regs = peripherals.USBD;
                self.armed_on_enable = regs.EPDATASTATUS.raw == other_status and
                    regs.EVENTS_ENDEPOUT[2].raw == 0 and regs.DTOGGLE.raw == 0x102 and
                    regs.SIZE.EPOUT[2].raw == 0 and regs.EPSTALL.raw == 2;
            }
            std.debug.assert((self.raw ^ value) & ~@as(u32, out_enable) == 0);
            self.raw = value;
        }
    };
    const EndEvent = struct {
        enable: *const OutEnable,

        fn write_raw(self: @This(), value: u32) void {
            const regs = peripherals.USBD;
            regs.EVENTS_ENDEPOUT[2].write_raw(value);
            // An OUT token here can leave a completion after a status snapshot.
            if (self.enable.raw & out_enable != 0) regs.EPDATASTATUS.raw |= out_status;
        }
    };

    for ([_]bool{ false, true }) |complete_at_disable| {
        microzig.testing_io.reset();
        const regs = peripherals.USBD;
        const enabled = 1 | (1 << 1) | out_enable;
        var enable: OutEnable = .{ .raw = enabled, .complete_at_disable = complete_at_disable };
        regs.EPDATASTATUS.raw = other_status;
        regs.EVENTS_EPDATA.raw = 1;
        regs.EVENTS_ENDEPOUT[2].raw = 1;
        regs.SIZE.EPOUT[2].raw = 64;
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable } };
        _ = dev.out.listen(2);

        try dev.clear_out_halt(.out(.ep2), .{
            .EPOUTEN = &enable,
            .EVENTS_USBRESET = &regs.EVENTS_USBRESET,
            .EPDATASTATUS = &regs.EPDATASTATUS,
            .EVENTS_ENDEPOUT = @as([8]EndEvent, @splat(.{ .enable = &enable })),
            .DTOGGLE = &regs.DTOGGLE,
            .EPSTALL = &regs.EPSTALL,
            .SIZE = &regs.SIZE,
        });
        try std.testing.expectEqual(other_status, regs.EPDATASTATUS.raw);
        try std.testing.expectEqual(0, regs.EVENTS_ENDEPOUT[2].raw);
        try std.testing.expectEqual(1, regs.EVENTS_EPDATA.raw);
        try std.testing.expectEqual(0x102, regs.DTOGGLE.raw);
        try std.testing.expectEqual(0, regs.SIZE.EPOUT[2].raw);
        try std.testing.expectEqual(enabled, enable.raw);
        try std.testing.expect(enable.armed_on_enable);
        try std.testing.expect(dev.out.listening[2]);
        try std.testing.expect(!dev.out.waiting[2]);
    }
}

test "Nordic bus reset keeps only EP0 OUT enabled during halt clear" {
    const ResetAt = enum { disable, retire, reenable };
    const OutEnable = struct {
        raw: u32 = 0b111,
        reset_at: ResetAt,
        write_count: usize = 0,

        fn bus_reset(self: *@This()) void {
            self.raw = 1;
            peripherals.USBD.EVENTS_USBRESET.raw = 1;
        }

        fn write_raw(self: *@This(), value: u32) void {
            self.write_count += 1;
            // Inject reset after software has prepared its read-modify-write.
            if ((self.write_count == 1 and self.reset_at == .disable) or
                (self.write_count == 2 and self.reset_at == .reenable)) self.bus_reset();
            self.raw = value;
        }
    };
    const EndEvent = struct {
        enable: *OutEnable,

        fn write_raw(self: @This(), value: u32) void {
            peripherals.USBD.EVENTS_ENDEPOUT[2].write_raw(value);
            if (self.enable.reset_at == .retire) self.enable.bus_reset();
        }
    };

    for ([_]ResetAt{ .retire, .disable, .reenable }) |reset_at| {
        microzig.testing_io.reset();
        const regs = peripherals.USBD;
        var enable: OutEnable = .{ .reset_at = reset_at };
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable } };
        try std.testing.expectError(error.Unavailable, dev.clear_out_halt(.out(.ep2), .{
            .EPOUTEN = &enable,
            .EVENTS_USBRESET = &regs.EVENTS_USBRESET,
            .EPDATASTATUS = &regs.EPDATASTATUS,
            .EVENTS_ENDEPOUT = @as([8]EndEvent, @splat(.{ .enable = &enable })),
            .DTOGGLE = &regs.DTOGGLE,
            .EPSTALL = &regs.EPSTALL,
            .SIZE = &regs.SIZE,
        }));
        try std.testing.expectEqual(1, enable.raw);
        try std.testing.expectEqual(1, regs.EVENTS_USBRESET.raw);
        if (reset_at != .reenable) try std.testing.expectEqual(0, regs.DTOGGLE.raw);
        try std.testing.expectEqual(@as(usize, switch (reset_at) {
            .retire => 1,
            .disable => 2,
            .reenable => 3,
        }), enable.write_count);
    }
}

test "Nordic CDC delivers an ACKed OUT packet after clear on an unhalted endpoint" {
    const Controller = usb.DeviceController(.{
        .device_triple = .unspecified,
        .bcd_device = .v1_00,
        .serial = "test",
        .device_capabilities = USBD.device_capabilities,
    }, &.{usb.Configuration(
        .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
        .{ .serial = usb.drivers.CDC{} },
    )});
    const io = microzig.testing_io;
    const regs = peripherals.USBD;

    for ([_]bool{ false, true }) |already_observed| {
        io.reset();
        io.dma_ready = true;
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        var ctl: Controller = .init;
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        const serial = &ctl.drivers().?.serial;
        const ep = serial.descriptor.ep_out.endpoint;
        const n: u3 = @intCast(@backingInt(ep.num));
        try std.testing.expect(!dev.interface.halted.contains(ep));
        try std.testing.expect(dev.out.listening[n]);

        io.out_packet = "abc";
        regs.SIZE.EPOUT[n].raw = 3;
        if (already_observed) {
            dev.out.arrived(n);
        } else {
            regs.EPDATASTATUS.raw = @as(u32, 1) << (16 + @as(u5, n));
            regs.EVENTS_EPDATA.raw = 1;
        }
        regs.BMREQUESTTYPE.raw = 2; // Standard endpoint OUT request.
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.clear_feature);
        regs.WVALUEL.raw = 0;
        regs.WINDEXL.raw = @as(u8, @bitCast(ep));
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);

        try std.testing.expectEqual(3, io.out_size_at_stall_write);
        try std.testing.expectEqual(0x100 | @as(u32, n), io.toggle_at_stall_write);
        var received: [3]u8 = undefined;
        try std.testing.expectEqual(0, serial.read(&received)); // Stage the completed packet from EasyDMA.
        try std.testing.expectEqualStrings("abc", received[0..serial.read(&received)]);
        dev.poll(&ctl);
        try std.testing.expectEqual(0, serial.read(&received));
    }
}

test "Nordic HID OUT clear retires a packet pending when SETUP is dispatched" {
    const report = comptime blk: {
        var builder: usb.HID_Report = .generic_desktop;
        builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
        builder.add_raw(.{ .main_collection = .Application });
        builder.add_raw(.{ .global_report_id = 1 });
        builder.add_data_dynamic("modifiers", u8, .keyboard, .lctrl, 8, .in);
        builder.add_data_static(8, .out);
        builder.add_raw(.{ .global_report_id = 2 });
        builder.add_data_selector("keys", .keyboard, 65, .out);
        break :blk builder.finalize();
    };
    const Configuration = usb.Configuration(.{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 }, .{
        .hid = usb.drivers.HID_Interrupt{ .subclass = .Unspecified, .protocol = .NoneRequired, .poll_interval = 1, .report = report },
    });
    const Controller = usb.DeviceController(.{
        .device_triple = .unspecified,
        .bcd_device = .v1_00,
        .serial = "test",
        .device_capabilities = USBD.device_capabilities,
    }, &.{Configuration});
    const config, _ = comptime Configuration.create(USBD.device_capabilities, &.{});
    const desc: config.Descriptor = .{};
    const ep = desc.drv.hid.ep_out.endpoint;
    const n = @backingInt(ep.num);
    const out_status = @as(u32, 1) << (16 + @as(u5, n));
    const stale = [_]u8{2} ++ @as([63]u8, @splat(0x5a));
    const fresh = [_]u8{ 1, 0x12 };
    const io = microzig.testing_io;
    const regs = peripherals.USBD;

    for ([_]bool{ false, true }) |already_observed| {
        io.reset();
        io.dma_ready = true;
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        var ctl: Controller = .init;
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);

        io.out_packet = &stale;
        regs.SIZE.EPOUT[n].raw = stale.len;
        if (already_observed) {
            dev.out.arrived(n);
        } else {
            regs.EPDATASTATUS.raw = out_status;
            regs.EVENTS_EPDATA.raw = 1;
        }
        try dev.interface.ep_halt(ep);
        regs.BMREQUESTTYPE.raw = 2; // Standard endpoint OUT request.
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.clear_feature);
        regs.WVALUEL.raw = 0;
        regs.WINDEXL.raw = @as(u8, @bitCast(ep));
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);

        io.out_packet = &fresh;
        regs.SIZE.EPOUT[n].raw = fresh.len;
        regs.EPDATASTATUS.raw = out_status;
        regs.EVENTS_EPDATA.raw = 1;
        dev.poll(&ctl);
        const hid = &ctl.drivers().?.hid;
        try std.testing.expectEqualSlices(u8, &fresh, hid.receive_report_bytes() orelse return error.MissingReport);
        try std.testing.expect(hid.receive_report_bytes() == null);
    }
}

test "poll waits for RTC0 to advance before first enabling USBD" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    io.reset();
    io.rtc_ticks = 42; // A stopped RTC may have a nonzero count.
    var dev = USBD.init();
    var ctl: testing.Ep0Recorder = .{};

    dev.poll(&ctl);
    dev.poll(&ctl);
    try std.testing.expectEqual(.detached, dev.power);
    try std.testing.expectEqual(0, regs.ENABLE.raw);
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);

    io.rtc_ticks += 2;
    dev.poll(&ctl);
    try std.testing.expectEqual(.enabling, dev.power);
    try std.testing.expectEqual(1, regs.ENABLE.raw);
}

test "device interface refuses endpoint operations before poll processes READY" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    io.reset();
    var dev = USBD.init();
    var ctl: testing.Ep0Recorder = .{};
    dev.poll(&ctl);
    io.rtc_ticks = 2;
    dev.poll(&ctl);
    try std.testing.expectEqual(.enabling, dev.power);
    regs.EVENTCAUSE.raw = CAUSE_READY;

    dev.interface.ep_ack(.ep0);
    dev.control.setup(.{ .request_type = 0x21, .request = 9, .length = 1 });
    dev.interface.ep_listen(.ep0, 1);
    try std.testing.expectEqual(0, dev.interface.ep_writev(.ep0, &.{"packet"}));
    var packet: [1]u8 = undefined;
    try std.testing.expectEqual(0, dev.interface.ep_readv(.ep0, &.{&packet}));
    const ep = testing.cdc_desc.ep_out.endpoint;
    dev.interface.ep_open(&testing.cdc_desc.ep_out);
    try std.testing.expect(!dev.interface.opened.contains(ep));
    try std.testing.expectError(error.Unavailable, USBD.ep_set_stall(&dev.interface, ep, .set));
    USBD.ep_close_all(&dev.interface);

    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(0, regs.TASKS_EP0RCVOUT.raw);
    try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[0].raw);
    try std.testing.expectEqual(0, regs.EPIN[0].PTR.raw);
    try std.testing.expectEqual(0, regs.EPOUTEN.raw);
    try std.testing.expectEqual(0, io.stall_writes);
    try std.testing.expect(!dev.dma.faulted);

    dev.poll(&ctl);
    try std.testing.expectEqual(.waiting_pwrrdy, dev.power);
    try std.testing.expectEqual(1, regs.EPOUTEN.raw);
}

test "poll retires the attachment after VBUS loss even if VBUS is already back" {
    const regs = peripherals.USBD;
    peripherals.CLOCK.HFCLKSTAT.raw = HFCLK_XTAL_RUNNING;
    defer peripherals.CLOCK.HFCLKSTAT.raw = 0;
    defer power_regs.* = .{};
    for ([_]bool{ true, false }) |vbus_returned| {
        microzig.testing_io.reset();
        var dev = USBD.init();
        var ctl: testing.ConfigurationController = .init;
        dev.poll(&ctl);
        microzig.testing_io.rtc_ticks = 2;
        dev.poll(&ctl);
        regs.EVENTCAUSE.raw = CAUSE_READY;
        dev.poll(&ctl);
        dev.poll(&ctl);
        try std.testing.expect(dev.is_connected());
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        try std.testing.expect(ctl.drivers() != null);
        const generation = dev.get_configuration_generation();

        // Leave stale endpoint ownership and a SET_CONFIGURATION in the old attachment.
        dev.in_pending[1] = 4;
        dev.in_busy[1] = true;
        dev.out.arrived(1);
        regs.EPINEN.raw = 0x03;
        regs.EPOUTEN.raw = 0x03;
        regs.EPIN[1].MAXCNT.raw = 4;
        regs.EVENTS_EP0SETUP.raw = 1;
        regs.EVENTS_EP0DATADONE.raw = 1;
        regs.EVENTS_EPDATA.raw = 1;
        power_regs.EVENTS_USBREMOVED.raw = @intFromBool(vbus_returned);
        power_regs.USBREGSTATUS.VBUSDETECT = if (vbus_returned) .VbusPresent else .NoVbus;
        power_regs.USBREGSTATUS.OUTPUTRDY = .NotReady;
        dev.poll(&ctl);
        try std.testing.expectEqual(.detached, dev.power);
        try std.testing.expect(ctl.drivers() == null);
        try std.testing.expectEqual(0, power_regs.EVENTS_USBREMOVED.raw);
        try std.testing.expectEqual(0, regs.USBPULLUP.raw);
        try std.testing.expectEqual(0, regs.ENABLE.raw);
        // The core reset callback must not touch endpoint MMIO after disable.
        try std.testing.expectEqual(0x03, regs.EPINEN.raw);
        try std.testing.expectEqual(generation +% 1, dev.get_configuration_generation());
        try std.testing.expectEqual(null, dev.in_pending[1]);
        try std.testing.expect(!dev.in_busy[1]);
        try std.testing.expect(!dev.out.waiting[1]);

        power_regs.USBREGSTATUS.VBUSDETECT = .VbusPresent;
        microzig.testing_io.rtc_ticks +%= 2;
        dev.poll(&ctl);
        try std.testing.expectEqual(.enabling, dev.power);
        dev.poll(&ctl);
        try std.testing.expectEqual(.enabling, dev.power);
        try std.testing.expectEqual(0, regs.USBPULLUP.raw);

        regs.EVENTCAUSE.raw = CAUSE_READY;
        dev.poll(&ctl);
        try std.testing.expectEqual(.waiting_pwrrdy, dev.power);
        try std.testing.expectEqual(1, regs.EPINEN.raw);
        try std.testing.expectEqual(1, regs.EPOUTEN.raw);
        try std.testing.expectEqual(0, regs.EPIN[1].MAXCNT.raw);
        try std.testing.expectEqual(0, regs.EVENTS_EP0SETUP.raw);
        try std.testing.expectEqual(0, regs.EVENTS_EP0DATADONE.raw);
        try std.testing.expectEqual(0, regs.EVENTS_EPDATA.raw);
        dev.poll(&ctl);
        try std.testing.expect(!dev.is_connected());
        try std.testing.expectEqual(0, regs.USBPULLUP.raw);

        power_regs.USBREGSTATUS.OUTPUTRDY = .Ready;
        dev.poll(&ctl);
        try std.testing.expect(dev.is_connected());
        try std.testing.expectEqual(1, regs.USBPULLUP.raw);
        dev.poll(&ctl);
        try std.testing.expect(ctl.drivers() == null);
        try std.testing.expectEqual(generation +% 1, dev.get_configuration_generation());
        try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[1].raw);
    }
}

test "poll holds the pull-up off for two RTC ticks after disable completes" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    io.reset();
    defer power_regs.* = .{};
    peripherals.CLOCK.HFCLKSTAT.raw = HFCLK_XTAL_RUNNING;
    defer peripherals.CLOCK.HFCLKSTAT.raw = 0;
    var dev = USBD.init();
    var ctl: testing.ConfigurationController = .init;

    dev.poll(&ctl);
    io.rtc_ticks = 2;
    dev.poll(&ctl);
    regs.EVENTCAUSE.raw = CAUSE_READY;
    dev.poll(&ctl);
    dev.poll(&ctl);
    try std.testing.expect(dev.is_connected());

    // VBUS and the regulator are already ready again when poll sees the removal.
    io.defer_usbd_disable = true;
    power_regs.EVENTS_USBREMOVED.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);

    // Model ENABLE reading back as enabled while hardware finishes disabling.
    try std.testing.expectEqual(1, regs.ENABLE.raw);
    io.rtc_ticks = 3;
    dev.poll(&ctl);
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);

    io.defer_usbd_disable = false;
    regs.ENABLE.raw = 0;
    io.rtc_ticks = std.math.maxInt(u24);
    dev.poll(&ctl);
    regs.EVENTCAUSE.raw = CAUSE_READY;
    dev.poll(&ctl);
    dev.poll(&ctl);
    try std.testing.expect(!dev.is_connected());
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);

    io.rtc_ticks = 0;
    dev.poll(&ctl);
    try std.testing.expectEqual(0, regs.ENABLE.raw);
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);

    io.rtc_ticks = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(1, regs.ENABLE.raw);
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);
    regs.EVENTCAUSE.raw = CAUSE_READY;
    dev.poll(&ctl);
    dev.poll(&ctl);
    try std.testing.expect(dev.is_connected());
    try std.testing.expectEqual(1, regs.USBPULLUP.raw);
}

test "device interface ignores endpoint operations from the detach callback" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const Controller = struct {
        resets: usize = 0,
        written: usb.types.PacketLength = 0,
        unavailable_stall_actions: usize = 0,

        pub fn on_bus_reset(self: *@This(), itf: *usb.DeviceInterface) void {
            self.resets += 1;
            itf.ep_open(&testing.cdc_desc.ep_out);
            const out_ep = testing.cdc_desc.ep_out.endpoint.num;
            for ([_]usb.DeviceInterface.StallAction{ .set, .clear, .clear_and_retire_out }) |action| {
                USBD.ep_set_stall(itf, .out(out_ep), action) catch |err| switch (err) {
                    error.Unavailable => self.unavailable_stall_actions += 1,
                    else => {},
                };
            }
            itf.ep_ack(.ep0);
            self.written = itf.ep_writev(.ep0, &.{"packet"});
            itf.ep_listen(out_ep, 64);
        }

        pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
    };

    io.reset();
    io.dma_ready = true;
    defer power_regs.* = .{};
    power_regs.USBREGSTATUS.VBUSDETECT = .NoVbus;
    var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
    var ctl: Controller = .{};
    regs.ENABLE.raw = 1;
    regs.USBPULLUP.raw = 1;
    regs.EPOUTEN.raw = 1;
    dev.poll(&ctl);

    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(.detached, dev.power);
    try std.testing.expectEqual(0, regs.ENABLE.raw);
    try std.testing.expectEqual(1, regs.EPOUTEN.raw);
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[0].raw);
    try std.testing.expectEqual(0, ctl.written);
    try std.testing.expectEqual(3, ctl.unavailable_stall_actions);
    try std.testing.expectEqual(0, io.stall_writes);
    try std.testing.expect(!dev.interface.opened.contains(testing.cdc_desc.ep_out.endpoint));
    try std.testing.expectEqual(out_flow.Flow{}, dev.out);
}

test "poll reconciles removal before enabling USBD or the pull-up" {
    const regs = peripherals.USBD;
    peripherals.CLOCK.HFCLKSTAT.raw = HFCLK_XTAL_RUNNING;
    defer peripherals.CLOCK.HFCLKSTAT.raw = 0;
    defer power_regs.* = .{};

    inline for (.{ testing.RegisterAccess.enable_prepared, .regulator_ready_read }) |boundary| {
        const Inject = struct {
            fn remove(access: testing.RegisterAccess) void {
                if (access == boundary) power_regs.EVENTS_USBREMOVED.raw = 1;
            }
        };
        microzig.testing_io.reset();
        var dev = USBD.init();
        var ctl: testing.ConfigurationController = .init;

        dev.poll(&ctl);
        microzig.testing_io.rtc_ticks = 2;
        if (boundary == .regulator_ready_read) {
            dev.poll(&ctl);
            regs.EVENTCAUSE.raw = CAUSE_READY;
            dev.poll(&ctl);
            try std.testing.expectEqual(.waiting_pwrrdy, dev.power);
        }
        {
            testing.on_register_access = Inject.remove;
            defer testing.on_register_access = null;
            dev.poll(&ctl);
        }
        try std.testing.expectEqual(0, power_regs.EVENTS_USBREMOVED.raw);
        try std.testing.expectEqual(.detached, dev.power);
        try std.testing.expect(!dev.is_connected());
        try std.testing.expectEqual(0, regs.ENABLE.raw);
        try std.testing.expectEqual(0, regs.USBPULLUP.raw);
        try std.testing.expectEqual(null, ctl.drivers());

        if (boundary == .regulator_ready_read) {
            dev.poll(&ctl); // Observe disable completion and start the hold.
            microzig.testing_io.rtc_ticks +%= 2;
        }
        dev.poll(&ctl);
        try std.testing.expectEqual(.enabling, dev.power);
        try std.testing.expectEqual(0, regs.USBPULLUP.raw);
    }
}

test "poll completes the enable workaround when removal or a DMA fault aborts startup" {
    const regs = peripherals.USBD;
    const Inject = struct {
        var completions: usize = 0;

        fn record(access: testing.RegisterAccess) void {
            if (access == .enable_workaround_completed) completions += 1;
        }
    };
    testing.on_register_access = Inject.record;
    defer testing.on_register_access = null;

    const cases = [_]struct { removed: bool, faulted: bool, ready_latched: bool }{
        .{ .removed = true, .faulted = false, .ready_latched = false },
        .{ .removed = true, .faulted = false, .ready_latched = true },
        .{ .removed = true, .faulted = true, .ready_latched = true },
        .{ .removed = false, .faulted = true, .ready_latched = false },
    };
    for (cases) |case| {
        microzig.testing_io.reset();
        Inject.completions = 0;
        var dev = USBD.init();
        var ctl: testing.Ep0Recorder = .{};

        dev.poll(&ctl);
        microzig.testing_io.rtc_ticks = 2;
        dev.poll(&ctl);
        try std.testing.expectEqual(.enabling, dev.power);
        try std.testing.expectEqual(1, regs.ENABLE.raw);
        try std.testing.expectEqual(0, Inject.completions);

        // VBUS has already returned, and READY may have latched before removal.
        if (case.ready_latched) regs.EVENTCAUSE.raw = CAUSE_READY;
        power_regs.EVENTS_USBREMOVED.raw = @intFromBool(case.removed);
        dev.dma.faulted = case.faulted;
        dev.poll(&ctl);

        try std.testing.expectEqual(.detached, dev.power);
        try std.testing.expectEqual(@as(u32, @intFromBool(case.faulted)), regs.ENABLE.raw);
        try std.testing.expectEqual(0, regs.USBPULLUP.raw);
        try std.testing.expectEqual(0, power_regs.EVENTS_USBREMOVED.raw);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.removed)), ctl.resets);
        try std.testing.expectEqual(case.faulted, dev.dma.faulted);
        dev.poll(&ctl);
        try std.testing.expectEqual(1, Inject.completions);
    }
}

test "EP0 EasyDMA reports cancellation in both directions on SETUP or reset" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const Inject = struct {
        fn setup(access: testing.RegisterAccess) void {
            if (access == .dma_begin) regs.EVENTS_EP0SETUP.raw = 1;
        }

        fn setup_then_clear(access: testing.RegisterAccess) void {
            setup(access);
            // Clear only in the mock to isolate the skipped result from the final
            // event read. Production leaves this latch for poll to consume.
            if (access == .dma_end) regs.EVENTS_EP0SETUP.raw = 0;
        }

        fn reset(access: testing.RegisterAccess) void {
            if (access == .dma_begin) regs.EVENTS_USBRESET.raw = 1;
        }
        fn reset_after_setup_read(access: testing.RegisterAccess) void {
            if (access == .setup_read) regs.EVENTS_USBRESET.raw = 1;
        }
    };
    const scenarios = [_]struct {
        inject: *const fn (testing.RegisterAccess) void,
        setup_pending: u32 = 0,
        reset_pending: u32 = 0,
    }{
        .{ .inject = Inject.setup, .setup_pending = 1 },
        .{ .inject = Inject.setup_then_clear },
        .{ .inject = Inject.reset, .reset_pending = 1 },
        .{ .inject = Inject.reset_after_setup_read, .reset_pending = 1 },
    };

    for ([_]usb.types.Dir{ .in, .out }) |dir| {
        io.reset();
        io.dma_ready = true;
        io.out_packet = "out";
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable } };
        var received: [3]u8 = @splat(0);
        const reply = "in";
        regs.EPIN[0].PTR.write_raw(@intFromPtr(reply));
        regs.EPIN[0].MAXCNT.write_raw(reply.len);
        regs.EPOUT[0].PTR.write_raw(@intFromPtr(&received));
        regs.EPOUT[0].MAXCNT.write_raw(received.len);

        for (scenarios) |scenario| {
            testing.on_register_access = scenario.inject;
            defer testing.on_register_access = null;
            try std.testing.expect(!dev.run_easydma(dir, 0));
            try std.testing.expectEqual(scenario.setup_pending, regs.EVENTS_EP0SETUP.raw);
            try std.testing.expectEqual(scenario.reset_pending, regs.EVENTS_USBRESET.raw);
            try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[0].raw);
            try std.testing.expectEqual(0, regs.TASKS_STARTEPOUT[0].raw);
            try std.testing.expect(!dev.dma.faulted);
            regs.EVENTS_EP0SETUP.raw = 0;
            regs.EVENTS_USBRESET.raw = 0;
        }

        try std.testing.expect(dev.run_easydma(dir, 0));
        switch (dir) {
            .in => try std.testing.expectEqualSlices(u8, reply, io.in_packet[0..io.in_len]),
            .out => try std.testing.expectEqualSlices(u8, io.out_packet, &received),
        }
    }
}

test "EP0 stage tasks veto SETUP and reset arriving during the guard" {
    const regs = peripherals.USBD;
    const Register = @FieldType(@TypeOf(regs.*), "EVENTS_EP0SETUP");
    const Inject = struct {
        fn setup_after_reset_read(access: testing.RegisterAccess) void {
            if (access == .reset_read) regs.EVENTS_EP0SETUP.raw = 1;
        }
        fn reset_after_setup_read(access: testing.RegisterAccess) void {
            if (access == .setup_read) regs.EVENTS_USBRESET.raw = 1;
        }
    };
    const cases = .{
        .{ ep0.Action.rcvout, &regs.TASKS_EP0RCVOUT },
        .{ ep0.Action.status, &regs.TASKS_EP0STATUS },
        .{ ep0.Action.stall, &regs.TASKS_EP0STALL },
    };
    microzig.testing_io.reset();
    var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
    inline for (cases) |case| {
        for ([_]*Register{ &regs.EVENTS_EP0SETUP, &regs.EVENTS_USBRESET }) |event| {
            event.raw = 1;
            dev.ep0_trigger(case[0]);
            try std.testing.expectEqual(0, case[1].raw);
            try std.testing.expectEqual(1, event.raw);
            event.raw = 0;
        }

        const events = [_]*Register{ &regs.EVENTS_EP0SETUP, &regs.EVENTS_USBRESET };
        const callbacks = [_]*const fn (testing.RegisterAccess) void{
            Inject.setup_after_reset_read,
            Inject.reset_after_setup_read,
        };
        for (events, callbacks) |event, inject| {
            testing.on_register_access = inject;
            defer testing.on_register_access = null;
            dev.ep0_trigger(case[0]);
            try std.testing.expectEqual(1, event.raw);
            try std.testing.expectEqual(0, case[1].raw);
            event.raw = 0;
        }

        dev.ep0_trigger(case[0]);
        try std.testing.expectEqual(1, case[1].raw);
    }
}

test "EP0 DMA reaches END but rejects both directions after SETUP or reset" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const Inject = struct {
        fn after_start(access: testing.RegisterAccess) bool {
            if (access != .ep0_task_write) return false;
            // The mock sets END synchronously with the task. Latch the event
            // after that write and before the driver reads and clears END.
            std.debug.assert(regs.EVENTS_ENDEPIN[0].raw != 0 or regs.EVENTS_ENDEPOUT[0].raw != 0);
            return true;
        }
        fn setup(access: testing.RegisterAccess) void {
            if (after_start(access)) regs.EVENTS_EP0SETUP.raw = 1;
        }
        fn reset(access: testing.RegisterAccess) void {
            if (after_start(access)) regs.EVENTS_USBRESET.raw = 1;
        }
    };
    const Register = @FieldType(@TypeOf(regs.*), "EVENTS_EP0SETUP");
    const cases = [_]struct { event: *Register, inject: *const fn (testing.RegisterAccess) void }{
        .{ .event = &regs.EVENTS_EP0SETUP, .inject = Inject.setup },
        .{ .event = &regs.EVENTS_USBRESET, .inject = Inject.reset },
    };
    for (cases) |case| {
        for ([_]usb.types.Dir{ .in, .out }) |dir| {
            io.reset();
            io.dma_ready = true;
            var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
            const packet = "old";
            testing.on_register_access = case.inject;
            defer testing.on_register_access = null;

            switch (dir) {
                .in => {
                    dev.control.setup(.{ .request_type = 0x80, .request = 0x42, .length = packet.len });
                    try std.testing.expectEqual(0, dev.interface.vtable.ep_writev(&dev.interface, .ep0, &.{packet}));
                    try std.testing.expectEqual(1, regs.TASKS_STARTEPIN[0].raw);
                    try std.testing.expectEqual(0, regs.EVENTS_ENDEPIN[0].raw);
                    try std.testing.expectEqualSlices(u8, packet, io.in_packet[0..io.in_len]);
                    try std.testing.expectEqual(packet.len, dev.control.remaining);
                },
                .out => {
                    io.out_packet = packet;
                    regs.SIZE.EPOUT[0].raw = packet.len;
                    const received = dev.easydma_out(0);
                    try std.testing.expectEqual(1, regs.TASKS_STARTEPOUT[0].raw);
                    try std.testing.expectEqual(0, regs.EVENTS_ENDEPOUT[0].raw);
                    try std.testing.expectEqualSlices(u8, packet, dev.bufs_out[0][0..packet.len]);
                    try std.testing.expectEqual(null, received);
                },
            }
            try std.testing.expectEqual(1, case.event.raw);
            try std.testing.expect(!dev.dma.faulted);
        }
    }
}

test "poll discards a superseded SETUP snapshot and dispatches the newer request" {
    const regs = peripherals.USBD;
    const Inject = struct {
        fn setup(access: testing.RegisterAccess) void {
            if (access != .setup_snapshot) return;
            regs.BREQUEST.raw = 0x43;
            regs.EVENTS_EP0SETUP.raw = 1;
        }
    };
    microzig.testing_io.reset();
    var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
    var ctl: testing.Ep0Recorder = .{};
    regs.BREQUEST.raw = 0x42;
    regs.EVENTS_EP0SETUP.raw = 1;
    {
        testing.on_register_access = Inject.setup;
        defer testing.on_register_access = null;
        dev.poll(&ctl);
    }
    try std.testing.expectEqual(null, ctl.last_request);
    try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw);
    dev.poll(&ctl);
    try std.testing.expectEqual(@as(?u8, 0x43), ctl.last_request);
}

test "poll leaves EP0DATADONE pending when reset arrives before it is examined" {
    const regs = peripherals.USBD;
    const Inject = struct {
        fn reset(access: testing.RegisterAccess) void {
            if (access == .dma_end) regs.EVENTS_USBRESET.raw = 1;
        }
        fn reset_during_guard(access: testing.RegisterAccess) void {
            if (access == .setup_read) regs.EVENTS_USBRESET.raw = 1;
        }
    };
    for ([_]*const fn (testing.RegisterAccess) void{ Inject.reset, Inject.reset_during_guard }) |inject| {
        microzig.testing_io.reset();
        microzig.testing_io.dma_ready = true;
        var dev: USBD = .{
            .interface = .{ .vtable = &USBD.vtable },
            .power = .connected,
            .control = .{ .direction = .in, .in_last = true },
        };
        var ctl: testing.Ep0Recorder = .{};
        dev.in_pending[1] = 1;
        regs.EVENTS_EP0DATADONE.raw = 1;
        {
            testing.on_register_access = inject;
            defer testing.on_register_access = null;
            dev.poll(&ctl);
        }
        try std.testing.expectEqual(1, regs.TASKS_STARTEPIN[1].raw);
        try std.testing.expectEqual(1, regs.EVENTS_USBRESET.raw);
        try std.testing.expectEqual(1, regs.EVENTS_EP0DATADONE.raw);
        try std.testing.expectEqual(0, ctl.in_packets);
        dev.poll(&ctl);
        try std.testing.expectEqual(1, ctl.resets);
        try std.testing.expectEqual(0, regs.EVENTS_EP0DATADONE.raw);
        try std.testing.expectEqual(0, ctl.in_packets);
    }
}

test "poll withholds EP0 OUT data superseded while restoring the USBD IRQ" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const Inject = struct {
        fn setup(access: testing.RegisterAccess) void {
            if (access == .out_irq_restored) regs.EVENTS_EP0SETUP.raw = 1;
        }
        fn reset(access: testing.RegisterAccess) void {
            if (access == .out_irq_restored) regs.EVENTS_USBRESET.raw = 1;
        }
    };
    const events = .{ &regs.EVENTS_EP0SETUP, &regs.EVENTS_USBRESET };
    inline for (events, .{ Inject.setup, Inject.reset }) |event, inject| {
        io.reset();
        io.dma_ready = true;
        io.irq_enabled = true;
        io.out_packet = "\x00\xc2\x01\x00\x00\x00\x08"; // 115200 baud, 8N1
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        var ctl: testing.Ep0Recorder = .{};
        dev.control.setup(.{ .request_type = 0x21, .request = 0x20, .length = 7 });
        _ = dev.control.listen();
        regs.SIZE.EPOUT[0].raw = @intCast(io.out_packet.len);
        regs.EVENTS_EP0DATADONE.raw = 1;
        testing.on_register_access = inject;
        defer testing.on_register_access = null;
        dev.poll(&ctl);
        try std.testing.expectEqual(1, event.raw);
        try std.testing.expect(io.irq_enabled);
        try std.testing.expectEqual(0, regs.EVENTS_ENDEPOUT[0].raw);
        try std.testing.expectEqualSlices(u8, io.out_packet, dev.bufs_out[0][0..io.out_packet.len]);
        try std.testing.expectEqual(0, ctl.out_packets);
        try std.testing.expect(!dev.control.out_waiting);
    }
}

test "poll withholds the EP0 IN callback if SETUP arrives after the status task" {
    const regs = peripherals.USBD;
    const Inject = struct {
        fn setup(access: testing.RegisterAccess) void {
            if (access == .ep0_task_write) regs.EVENTS_EP0SETUP.raw = 1;
        }
    };
    microzig.testing_io.reset();
    var dev: USBD = .{
        .interface = .{ .vtable = &USBD.vtable },
        .power = .connected,
        .control = .{ .direction = .in, .in_last = true },
    };
    var ctl: testing.Ep0Recorder = .{};
    regs.BREQUEST.raw = 0x43;
    regs.EVENTS_EP0DATADONE.raw = 1;
    {
        testing.on_register_access = Inject.setup;
        defer testing.on_register_access = null;
        dev.poll(&ctl);
    }
    try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw);
    try std.testing.expectEqual(0, ctl.in_packets);
    dev.poll(&ctl);
    try std.testing.expectEqual(@as(?u8, 0x43), ctl.last_request);
    try std.testing.expectEqual(0, ctl.in_packets);
}
