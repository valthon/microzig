//! USB device implementation
//!
//! References:
//! * RP2XXX HAL (port/raspberrypi/rp2xxx/src/hal/usb.zig)
//! * https://github.com/nrf-rs/nrf-usbd

const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.usb_dev);
// The default Zig test runner fails any test that emits an error log. The host
// deliberately injects the faults that stop the function and checks the stop.
const log_fault = if (builtin.is_test) log.warn else log.err;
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

    /// CMSIS Core (core_cm4.h, NVIC_SystemReset), as `hal/radio/ble.zig:nvic_system_reset`.
    /// Does not return.
    fn system_reset() void {
        const scb = cpu.peripherals.scb;
        cpu.dsb();
        scb.AIRCR.write(.{
            .VECTRESET = 0,
            .VECTCLRACTIVE = 0,
            .SYSRESETREQ = 1,
            .PRIGROUP = scb.AIRCR.read().PRIGROUP,
            .ENDIANNESS = 0,
            .VECTKEY = 0x05FA,
        });
        cpu.dsb();
        while (true) cpu.nop();
    }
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

/// How long an EP0 action is watched for a new SETUP after it takes effect, in DWT cycles and
/// at most as many loop turns: 4 us at 64 MHz. A SETUP can take over a task written shortly
/// before EVENTS_EP0SETUP reads set, and the bench saw every such SETUP within a poll of this
/// length (docs/design/usb-device.md, "Nordic EP0 action racing a new SETUP", EP0 action
/// timing budget, and CF in EP0 race bench).
const ep0_confirm_cycles: u32 = 256;

/// How long the watch of an EP0 IN load waits for ENDEPIN[0] with PRIMASK set before it goes
/// on unmasked: 16 us at 64 MHz (same section, timing budget). An 8-byte EP0 IN EasyDMA took
/// 214 cycles on the bench; a 64-byte one is not measured.
const ep0_dma_masked_cycles: u32 = 1024;

/// The site under which `USBD.ep0_mask` enters its section. In a BLE image it is a member of
/// `hal/radio/ble.zig:CriticalSectionSite`, so the self-test reports it beside the BLE glue's
/// sites; without BLE no image times critical sections.
const ep0_section_site = if (ble_enabled) microzig.hal.ble.CriticalSectionSite.usbd_ep0 else .usbd_ep0;
const Ep0Sections = microzig.interrupt.critical_sections(ep0_section_site);
const Ep0Section = @TypeOf(Ep0Sections.enter_critical_section());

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

/// How long the pull-up stays off after the poll that sees the disable complete, in ticks of
/// the HAL's time RTC: at least 2 ms (docs/design/usb-device.md, "Controlled detach when
/// in-place retirement does not qualify"), well above the 2.5 us TDDIS of USB 2.0 §7.1.7.3
/// and Table 7-13. That RTC counts at 32768 Hz: the HAL never writes its PRESCALER
/// (`hal/time.zig`), and an RTC counts at 32768 / (PRESCALER + 1) Hz (nrfx v4.7.1,
/// hal/nrf_rtc.h, `NRF_RTC_INPUT_FREQ` and `NRF_RTC_FREQ_TO_PRESCALER`). The sample that starts
/// the hold can fall just before a tick, so a release at N ticks past it is only more than
/// N - 1 periods later. `hal/time.zig` runs that RTC on the LFRC, calibrated once at init. The
/// calibrated LFRC is a "32.768 kHz +/-500 ppm RC oscillator" (nRF52840 PS v1.11, CLOCK, feature
/// list), and "The LFRC frequency will be affected by variation in temperature" (same chapter,
/// "32.768 kHz RC oscillator (LFRC)"), which a single calibration does not follow. The hold is
/// sized for an RTC up to `detach_hold_fast_percent` fast, far beyond the calibrated tolerance:
/// 69 periods of 30.5 us shortened by 5 % are 2005 us.
const DETACH_HOLD_TICKS = 70;
/// How fast the hold's RTC may run, in percent above 32768 Hz, while the hold stays 2 ms.
const detach_hold_fast_percent = 5;

/// How long a retirement waits after its fence, EPOUTEN off for OUT or the disarm for IN,
/// before it reads the endpoint, in DWT cycles: 100 us at 64 MHz. A transaction on the wire at
/// the fence still completes: an OUT packet latched and an IN ACK landed up to 47.2 us after it
/// (observed on nRF52840), and a full-speed 64-byte bulk transaction takes at most 59.2 us
/// (USB 2.0 §5.11.3). Read before it lands, an OUT packet would be copied twice and an IN ACK
/// taken as the next packet's completion (docs/design/usb-device.md, "Nordic IN retirement
/// guard").
const retire_guard_cycles: u32 = 6400;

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
    cdc_dtr: if (microzig.options.hal.usb_track_dtr) std.StaticBitSet(256) else void =
        if (microzig.options.hal.usb_track_dtr) .empty else {},
    terminal_generation: if (microzig.options.hal.usb_track_dtr) u32 else void = if (microzig.options.hal.usb_track_dtr) 0 else {},
    /// A timed-out DMA still owns its buffer and anomaly 199 workaround. Only a system
    /// reset may recover this instance; no further peripheral tasks or buffer reuse.
    dma: DMA = .{},

    bufs_in: [NUM_EP][MAX_PACKET_SIZE]u8 align(4) = @splat(@splat(0)),
    bufs_out: [NUM_EP][MAX_PACKET_SIZE]u8 align(4) = @splat(@splat(0)),
    eps_in: [NUM_EP]EP_Config = @splat(.{}),
    eps_out: [NUM_EP]EP_Config = @splat(.{}),
    /// Where the control transfer on endpoint 0 stands.
    control: ep0.Control = .{},
    /// A confirm saw a SETUP after an EP0 action and stalled it: the request it latched may
    /// have taken over the action, so `poll` stalls it again and does not dispatch it, unless
    /// the request `poll` reads is SET_ADDRESS. Set only by a confirm (`ep0_watch`), never for
    /// a SET_ADDRESS; cleared by `poll`'s SETUP branch and by
    /// `reset_endpoint_state` (reset, detach, enable). Foreground only.
    refused: bool = false,
    /// `poll` dispatched the current SETUP to the controller, and EP0 data and status arms
    /// may belong to it (docs/design/usb-device.md, "EP0 stale arms"). Set by `poll`'s SETUP
    /// branch; cleared by a refusal, a retired capture and `reset_endpoint_state`.
    /// Foreground only.
    ep0_owned: bool = false,
    /// The length of the packet of a control write's data stage that `poll` copied into
    /// `bufs_out[0]`, found current after the copy, and told the controller of.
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
    /// `stop_function` stopped the function under a configuration that core still holds: the
    /// next `poll` tells core through `on_bus_reset`. Foreground only.
    core_stale: bool = false,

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
        .ep0_current = ep0_current,
        .signal_resume = signal_resume,
        .ep_retire = ep_retire,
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
        // The EP0 confirm waits count DWT cycles. They are bounded in loop turns as well, so
        // a counter that cannot be enabled only makes them end by turns.
        suspend_io.enable_counter() catch {};
        return .{
            .interface = .{ .vtable = &vtable },
        };
    }

    /// The pull-up is active and USB service has no latched EasyDMA fault.
    /// Check the controller separately for an active configuration.
    pub fn is_connected(self: *const Self) bool {
        return self.power == .connected and !self.dma.faulted;
    }

    /// At least one CDC interface has DTR asserted on a connected bus.
    pub fn terminal_open(self: *const Self) bool {
        if (!microzig.options.hal.usb_track_dtr) @compileError("terminal_open requires usb_track_dtr");
        return self.is_connected() and self.cdc_dtr.findFirstSet() != null;
    }

    /// Counts DTR rising edges across all CDC interfaces.
    pub fn get_terminal_generation(self: *const Self) u32 {
        return self.terminal_generation;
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
                if (self.core_stale) {
                    // Calls back into the port are inert while detached, as after VBUS loss.
                    self.core_stale = false;
                    controller.on_bus_reset(&self.interface);
                }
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
                    peripherals.USBD.EVENTS_EP0SETUP.write_raw(0);
                    self.reset();
                    // A fresh attachment starts a fresh configuration lifetime, whatever
                    // revoked the last one (docs/design/usb-device.md, "Reacquiring the
                    // controller after detach").
                    self.interface.lifetime = .live;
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

                // Bus reset, also one that revoked the configuration from inside a callback
                // or submission and is left latched for this branch (`usb.DeviceInterface.
                // Lifetime`). It runs before any SETUP or completion, which it retires.
                if (peripherals.USBD.EVENTS_USBRESET.raw != 0 or self.interface.lifetime == .unavailable) {
                    // A SETUP latched with the reset is discarded. One latched after
                    // these clears stays latched through `reset` and `on_bus_reset`, and
                    // the next poll's SETUP branch dispatches it ("SETUP latched with a
                    // bus reset" in docs/design/usb-device.md).
                    peripherals.USBD.EVENTS_EP0SETUP.write_raw(0);
                    peripherals.USBD.EVENTS_EP0DATADONE.write_raw(0);
                    peripherals.USBD.EVENTS_USBRESET.write_raw(0);
                    if (builtin.is_test) testing.after_register_access(.usb_reset_cleared);

                    self.reset();
                    self.configuration_generation +%= 1;
                    // The reset ends the revoked lifetime (core's `on_bus_reset` does too).
                    self.interface.lifetime = .live;
                    if (microzig.options.hal.usb_track_dtr) self.cdc_dtr = .empty;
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
                        if (!self.interface.live()) return;
                    }
                    peripherals.USBD.EVENTS_EP0SETUP.write_raw(0);
                    // Aborted control transfer: drop stale DATADONE so it can't
                    // trigger on_buffer for the next transfer.
                    peripherals.USBD.EVENTS_EP0DATADONE.write_raw(0);

                    const setup = read_setup();
                    if (builtin.is_test) testing.after_register_access(.setup_snapshot);
                    // A confirm saw this SETUP, or one that this one replaced, after an EP0
                    // action, and stalled it. Its request may have taken over that action, and
                    // the host saw it fail, so it is not dispatched: its side effects would be
                    // ones the host does not know of (docs/design/usb-device.md, "Nordic EP0
                    // action racing a new SETUP", "A refused request").
                    //
                    // A confirm never refuses SET_ADDRESS, but one can replace the refused
                    // request before this read. It is dispatched all the same: the peripheral
                    // answers it by itself, whatever the port refused before it, and software
                    // shall not process it "other than updating its state machine" (nRF52840
                    // PS v1.11 §6.35.9, Note), which is the controller's.
                    const refused = self.refused and !ep0.is_set_address(@bitCast(setup.request_type), setup.request);
                    self.refused = false;
                    self.ep0_owned = false;
                    if (refused) self.control = .refused;
                    // A newer SETUP can replace those registers while we read them. It did
                    // not meet the action that was refused, and the next poll dispatches it.
                    if (ep0_superseded()) return;
                    if (refused) {
                        // Stall it again, so that a request that replaced the refused one is
                        // not left NAKing until the host gives up; a new SETUP overrides an EP0
                        // stall (nRF52840 PS v1.11 §6.35.8, Note).
                        self.ep0_trigger(.stall);
                    } else {
                        self.control.setup(ep0_setup(&setup));
                        self.opened_in = 0;
                        self.opened_out = 0;
                        self.ep0_owned = true;
                        controller.on_setup_req(&self.interface, &setup);
                        // Leave the event for the reset path and skip the old reply and completions.
                        // A revoked lifetime skips them too, and every later access to the
                        // peripheral in this poll: a request that ended in `Detached` has stopped
                        // it (docs/design/usb-device.md, "Exiting a revoked SETUP").
                        if (self.dma.faulted or !self.interface.live() or
                            peripherals.USBD.EVENTS_USBRESET.raw != 0) return;
                        // USB 2.0 §9.2.7 stalls unsupported requests. Track DTE present
                        // (CDC PSTN 1.2 §6.3.12, bit 0) only after the controller accepts.
                        if (microzig.options.hal.usb_track_dtr and
                            self.control.answered and !self.control.stalled and
                            @as(u8, @bitCast(setup.request_type)) == 0x21 and
                            setup.request == 0x22 and setup.length.native() == 0)
                        {
                            // The low byte of wIndex selects the interface (USB 2.0 §9.3.4).
                            if (std.math.cast(u8, setup.index.native())) |interface_number| {
                                const open = setup.value.native() & 1 != 0;
                                if (open and !self.cdc_dtr.isSet(interface_number)) self.terminal_generation +%= 1;
                                self.cdc_dtr.setValue(interface_number, open);
                            }
                        }
                        self.ep0_trigger(self.control.setup_handled());
                    }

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
                        if (!self.interface.live()) return;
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
                            if (self.dma.faulted or !self.interface.live()) return;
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
                        //
                        // The manual orders neither the bytes nor SIZE.EPOUT[0] against a
                        // replacement SETUP (nRF52840 PS v1.11 §§6.35.8-9). A capture is this
                        // request's only if no SETUP or reset is latched from SIZE.EPOUT[0]
                        // through the post-copy check: `easydma_out` checks before
                        // STARTEPOUT[0] and after ENDEPOUT[0], and the check below repeats it
                        // once the USBD IRQ is restored. That is the check the bench
                        // qualified (docs/design/usb-device.md, "EP0 stale-arm hardware
                        // tests", H15). A capture that fails it is retired: no delivery,
                        // next EP0RCVOUT or status, and a STALL that the latched event's
                        // guard withholds, so the next poll serves the replacement.
                        .out => if (self.control.out_data_stage()) {
                            const size = self.easydma_out(0) orelse {
                                if (self.dma.faulted) {
                                    self.retire_ep0_out();
                                } else if (ep0_superseded()) {
                                    // The guard before STARTEPOUT[0] or the post-copy check
                                    // saw it; both events stay latched until poll takes them.
                                    self.retire_ep0_out();
                                }
                                return;
                            };
                            // SETUP or reset can latch while the DMA caller
                            // restores the USBD IRQ after checking END.
                            if (ep0_superseded()) {
                                self.retire_ep0_out();
                                return;
                            }
                            if (self.control.deliver) {
                                // The controller listened for it. It reads the packet
                                // (`ep_readv`) and asks for the next one or for the
                                // status stage; if it does neither, the request is
                                // stalled.
                                self.control_out_len = size;
                                self.control.out_arrived();
                                controller.on_buffer(&self.interface, .out(.ep0));
                                if (self.dma.faulted or !self.interface.live()) return;
                                self.ep0_trigger(self.control.out_handled());
                            } else {
                                // The controller accepted the request unseen and is
                                // not told of its data.
                                self.ep0_trigger(self.control.out_packet(@intCast(size), self.eps_out[0].max_packet_size));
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
                            // A reset or stop the callback's submission met retires the rest
                            // of this status with the configuration.
                            if (self.dma.faulted or !self.interface.live()) return;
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
                        if (self.dma.faulted or !self.interface.live()) return;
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
        // A revoked configuration: an `Unavailable` leaves the reset to the next poll, and
        // after a `Detached` the peripheral is stopped and must not be touched.
        if (!self.interface.live()) return;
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
            if (microzig.options.hal.usb_track_dtr) self.cdc_dtr = .empty;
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

    /// Leaves EVENTS_EP0SETUP to the caller, which clears it before EVENTS_USBRESET.
    fn reset(self: *Self) void {
        peripherals.USBD.EPDATASTATUS.write_raw(0xFFFFFFFF); // W1C all
        peripherals.USBD.EPSTATUS.write_raw(0xFFFFFFFF); // W1C all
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
        // The request after a reset is a new SETUP, which does not inherit an old task
        // (docs/design/usb-device.md, "Nordic EP0 action racing a new SETUP").
        self.refused = false;
        self.ep0_owned = false;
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
        var io: DMA_IO = .{ .dev = self, .dir = dir, .i = i };
        defer io.unmask();
        const was_faulted = self.dma.faulted;
        if (!self.dma.run(&io)) {
            if (!was_faulted) self.quarantine();
            return false;
        }
        if (io.skipped) return false;
        // A task that was issued owns EasyDMA through END, even if the transfer
        // is now stale. Leave the event for poll and drop the obsolete result.
        return i != 0 or !ep0_superseded();
    }

    /// A missing EasyDMA END: the transfer may still own its buffer and the anomaly 199
    /// workaround (`dma`), so only a system reset may touch the peripheral again. It is issued
    /// here, in the fault path, so that recovery never waits for a later poll or a VBUS loss
    /// (docs/design/usb-device.md, "Controller retirement and fault actions", Nordic). On the
    /// target it does not return; the revocation is for the host tests, where it does.
    fn quarantine(self: *Self) void {
        self.interface.revoke(.detached);
        suspend_io.system_reset();
    }

    const DMA_IO = struct {
        dev: *Self,
        dir: usb.types.Dir,
        i: u4,
        skipped: bool = false,
        /// EP0 IN only: the masked section that the guard, the write and the confirm run in,
        /// while it is held.
        section: ?Ep0Section = null,
        /// EP0 IN only: the confirm still watches for a SETUP. A SETUP sighting, stalled or
        /// left to `poll`, or a USBRESET sighting ends the watch; the wait for ENDEPIN[0] goes
        /// on.
        watching: bool = false,

        fn ep0_in(io: *const @This()) bool {
            return io.i == 0 and io.dir == .in;
        }
        /// Leaves the section if it is held. `run_easydma` defers it, so every path leaves;
        /// the masked bound and `end` call it earlier, for the timing.
        fn unmask(io: *@This()) void {
            if (io.section) |section| {
                io.section = null;
                ep0_unmask(section);
            }
        }

        pub fn begin(_: *@This()) void {
            errata.dma_begin();
            if (builtin.is_test) testing.after_register_access(.dma_begin);
        }
        pub fn start(io: *@This()) void {
            // Check after the anomaly 199 pre-DMA write as well as PTR, MAXCNT
            // and the END clear. STARTEPIN0 captures that buffer for USB traffic
            // (nRF52840 PS v1.11, §6.35.8, Tasks).
            if (io.ep0_in()) {
                // An EP0 IN load is guarded, written and confirmed with PRIMASK set: the
                // IN data is exposed to a new SETUP from the start of the EasyDMA (DMAa in
                // docs/design/usb-device.md, EP0 race bench).
                io.section = ep0_mask();
                io.skipped = !ep0_task(&peripherals.USBD.TASKS_STARTEPIN[0]);
                io.watching = !io.skipped;
                return;
            }
            if (io.i == 0) {
                // EP0 OUT keeps the guard alone: the copy only moves a received packet to
                // RAM, and for OUT "it is up to software to allow the next transaction over
                // USB" (§6.35.8, Tasks). The post-DMA check drops a superseded result.
                io.skipped = !ep0_task(&peripherals.USBD.TASKS_STARTEPOUT[0]);
                return;
            }
            suspend_io.start_dma(io.dir, io.i);
        }
        pub fn wait(io: *@This()) bool {
            // With no task issued there is no END to wait for. The workaround
            // can be cleared immediately because no DMA owns the channel.
            if (io.skipped) return true;
            if (io.ep0_in()) return io.dev.wait_ep0_in(io);
            return wait_easydma(io.dir, io.i);
        }
        pub fn end(io: *@This()) void {
            errata.dma_end();
            if (builtin.is_test) testing.after_register_access(.dma_end);
            if (io.ep0_in() and io.watching) {
                // The IN transaction is armed at ENDEPIN[0] (§6.35.8, Tasks): watch for
                // `ep0_confirm_cycles` after it, masked again if the END came unmasked.
                if (io.section == null) io.section = ep0_mask();
                io.dev.ep0_confirm();
            }
            io.unmask();
        }
    };

    /// The wait for ENDEPIN[0] after an EP0 IN load, which is also its confirm until the END
    /// (docs/design/usb-device.md, "Nordic EP0 action racing a new SETUP", Decision, step 3).
    /// Each turn looks for a SETUP while the watch lasts, through `ep0_watch`, which writes the
    /// STALL at first sight where one is due, with the anomaly 199 workaround still applied
    /// (nRF52840 Revision 3 Errata, anomaly 199), and then for the END. With PRIMASK set for at
    /// most `ep0_dma_masked_cycles` cycles and as many turns; then the section is left and the wait
    /// goes on as `wait_easydma`'s does, to `EASYDMA_WAIT_TURNS`, where `ep0_watch` enters the
    /// section again only for a SETUP it sees, to check it and write the STALL. A task already
    /// issued keeps EasyDMA through END (§6.35.8, Events), so a SETUP sighting, with or without a
    /// STALL, or a reset ends only the watch.
    fn wait_ep0_in(self: *Self, io: *DMA_IO) bool {
        const start = suspend_io.cycles();
        var turns: u32 = 0;
        while (turns < EASYDMA_WAIT_TURNS) : (turns += 1) {
            if (builtin.is_test) testing.after_register_access(.ep0_confirm_turn);
            if (io.watching and self.ep0_watch(io.section != null) != .clear) io.watching = false;
            if (peripherals.USBD.EVENTS_ENDEPIN[0].raw != 0) {
                peripherals.USBD.EVENTS_ENDEPIN[0].write_raw(0);
                if (builtin.is_test) testing.after_register_access(.ep0_in_end);
                return true;
            }
            if (io.section != null and (turns + 1 >= ep0_dma_masked_cycles or
                suspend_io.cycles() -% start >= ep0_dma_masked_cycles)) io.unmask();
        }
        return false;
    }

    /// Enters the masked section of an EP0 action, through the timed wrapper so that a BLE
    /// image's self-test reports it (`ep0_section_site`). Not inlined: every EP0 section is
    /// then entered from one return address, and the self-test counts one site.
    noinline fn ep0_mask() Ep0Section {
        return Ep0Sections.enter_critical_section();
    }

    fn ep0_unmask(section: Ep0Section) void {
        section.leave();
        if (builtin.is_test) testing.after_register_access(.ep0_section_left);
    }

    const Watch = enum { clear, setup, reset };

    /// One look for a SETUP or a reset during a confirm. On a SETUP, TASKS_EP0STALL is
    /// written at once and the request is refused (`refused`), with one exception, which
    /// `poll` then dispatches as any other request: SET_ADDRESS, after any task. A request
    /// without a data stage is refused too: it may already have taken a status task, and
    /// its handler must not run after the host has seen it succeed
    /// (docs/design/usb-device.md, "EP0 stale arms"). The SETUP registers are valid once
    /// EP0SETUP is set (nRF52840 PS v1.11, §6.35.8, Events). A reset alone only ends the
    /// watch: the request after it is a new SETUP. Neither event is cleared here; `poll` owns
    /// both.
    ///
    /// `masked` tells whether the caller holds the EP0 section. If it does not (the unmasked
    /// part of `wait_ep0_in`), the section is entered once EP0SETUP reads set, so that the
    /// reads of the latched request and the STALL write run with PRIMASK set: no interrupt
    /// can come between the check and the write and let a SET_ADDRESS replace the request
    /// there.
    fn ep0_watch(self: *Self, masked: bool) Watch {
        if (peripherals.USBD.EVENTS_EP0SETUP.raw != 0) {
            const section: ?Ep0Section = if (masked) null else ep0_mask();
            defer if (section) |held| ep0_unmask(held);
            // "The USBD peripheral handles the SetAddress transfer by itself. As a
            // consequence, the software shall not process this command other than updating
            // its state machine [...], nor initiate a status stage" (§6.35.9, Note): no task
            // is written for it, whatever task it may have taken over. Only the two registers
            // that name it are read, so that any other STALL is written at once (design step 3).
            if (latched_set_address()) return .setup;
            if (builtin.is_test) testing.after_register_access(.ep0_request_checked);
            peripherals.USBD.TASKS_EP0STALL.write_raw(1);
            self.refused = true;
            return .setup;
        }
        if (peripherals.USBD.EVENTS_USBRESET.raw != 0) return .reset;
        return .clear;
    }

    /// Step 3 of the decision for an action that takes effect when it is written, or for an
    /// EP0 IN load after its ENDEPIN[0]: watch for `ep0_confirm_cycles` cycles, and at most as
    /// many turns, so that a stopped counter cannot hold PRIMASK for longer.
    fn ep0_confirm(self: *Self) void {
        const start = suspend_io.cycles();
        var turns: u32 = 0;
        while (turns < ep0_confirm_cycles) : (turns += 1) {
            if (builtin.is_test) testing.after_register_access(.ep0_confirm_turn);
            if (self.ep0_watch(true) != .clear) return;
            if (suspend_io.cycles() -% start >= ep0_confirm_cycles) break;
        }
    }

    fn read_setup() usb.types.SetupPacket {
        return .{
            .request_type = @bitCast(@as(u8, @intCast(peripherals.USBD.BMREQUESTTYPE.raw))),
            .request = @intCast(peripherals.USBD.BREQUEST.raw),
            .value = .from(@as(u16, @intCast(peripherals.USBD.WVALUEH.raw)) << 8 | @as(u16, @intCast(peripherals.USBD.WVALUEL.raw))),
            .index = .from(@as(u16, @intCast(peripherals.USBD.WINDEXH.raw)) << 8 | @as(u16, @intCast(peripherals.USBD.WINDEXL.raw))),
            .length = .from(@as(u16, @intCast(peripherals.USBD.WLENGTHH.raw)) << 8 | @as(u16, @intCast(peripherals.USBD.WLENGTHL.raw))),
        };
    }

    /// Whether the latched SETUP is SET_ADDRESS, from BMREQUESTTYPE and BREQUEST.
    fn latched_set_address() bool {
        return ep0.is_set_address(
            @intCast(peripherals.USBD.BMREQUESTTYPE.raw),
            @intCast(peripherals.USBD.BREQUEST.raw),
        );
    }

    fn ep0_setup(setup: *const usb.types.SetupPacket) ep0.Setup {
        return .{
            .request_type = @bitCast(setup.request_type),
            .request = setup.request,
            .length = setup.length.native(),
        };
    }

    /// Mask the USBD notification IRQ while manipulating endpoint ownership. Foreground
    /// callers restore its previous enable state; the ISR only signals foreground work.
    fn usbd_interrupt_off() void {
        cpu.interrupt.disable(.USBD);
        // The barriers CMSIS's `__NVIC_DisableIRQ` puts after the same write.
        cpu.dsb();
        cpu.isb();
    }

    /// `usb.DeviceInterface.ep0_current`: the dispatched request still owns EP0 and no
    /// replacement SETUP or reset is latched.
    fn ep0_current(itf: *usb.DeviceInterface) bool {
        const self: *Self = @fieldParentPtr("interface", itf);
        return self.ep0_owned and !self.control.stalled and !self.dma.faulted and
            self.endpoints_ready() and !ep0_superseded();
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

    /// The guard: like TinyUSB's nrf5x DCD (ep0_superseded and dma_dispatch_isr), give a
    /// latched SETUP priority over an old EP0 action. Only foreground clears the
    /// event here, so there is no deferred action for a prior software generation.
    /// Select the task before the checks and read USBRESET last. nRF52840 PS
    /// v1.11 (§§6.35.9, 6.35.13) specifies separate event and task registers and
    /// describes no atomic check-and-trigger. Either event can still latch between its
    /// final read and the task write, and a SETUP can take over a task written shortly
    /// before EVENTS_EP0SETUP reads set: the confirm after the write handles both, except
    /// for EP0 OUT (see `DMA_IO.start`).
    inline fn ep0_task(task: anytype) bool {
        if (ep0_superseded()) return false;
        if (builtin.is_test) testing.after_register_access(.ep0_guard_passed);
        task.write_raw(1);
        if (builtin.is_test) testing.after_register_access(.ep0_task_write);
        return true;
    }

    /// Guards, writes and confirms an EP0 stage task with PRIMASK set, and stalls a SETUP that
    /// appears after the write (docs/design/usb-device.md, "Nordic EP0 action racing a new
    /// SETUP", Decision, steps 1 to 4). The guard cannot see a SETUP that takes over the task
    /// shortly before EVENTS_EP0SETUP reads set (K1 in that section's bench); the confirm sees
    /// it after the write.
    fn ep0_trigger(self: *Self, action: ep0.Action) void {
        if (self.dma.faulted) return;
        switch (action) {
            .none => {},
            .rcvout => self.ep0_stage(&peripherals.USBD.TASKS_EP0RCVOUT),
            .status => self.ep0_stage(&peripherals.USBD.TASKS_EP0STATUS),
            .stall => self.ep0_stage(&peripherals.USBD.TASKS_EP0STALL),
        }
    }

    fn ep0_stage(self: *Self, task: anytype) void {
        const section = ep0_mask();
        defer ep0_unmask(section);
        if (!ep0_task(task)) return;
        self.ep0_confirm();
    }

    /// Retires a control write whose data-stage capture is not delivered: the copy failed,
    /// or a SETUP or reset was latched before its post-copy check ended. The request gives up
    /// EP0 and takes no next EP0RCVOUT or status. Its STALL is written only if no SETUP or
    /// reset is latched (`ep0_task`); otherwise the next poll serves that event.
    fn retire_ep0_out(self: *Self) void {
        self.ep0_owned = false;
        self.ep0_trigger(self.control.out_failed());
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
    /// `poll` took the packet out of the endpoint, and checked it, before it reported it.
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
        // Every refusal below of a packet the class owes a completion for revokes the
        // configuration first, so the class does not wait for one (docs/design/usb-device.md,
        // "CDC ACM terminal sessions", IN acceptance).
        if (!itf.live()) return 0;
        if (!self.endpoints_ready()) {
            // Not attached: a data packet can only be from a configuration that is gone.
            if (ep_num != .ep0) itf.revoke(.detached);
            return 0;
        }
        // EP0 data and status belong to the dispatched request only; `ep0_task` checks for
        // a replacement or reset again at the task write.
        if (ep_num == .ep0 and !self.ep0_owned) return 0;
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted) return 0;
        // A pending reset/reconfiguration invalidates the caller's endpoint state.
        // nRF52840 PS v1.1, USBD, "Bulk and interrupt transactions":
        // a bus reset disables the data endpoints. The reset branch of the next poll retires
        // the configuration.
        if (peripherals.USBD.EVENTS_USBRESET.raw != 0) {
            itf.revoke(.unavailable);
            return 0;
        }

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
        // rewrite the packet the host may be reading, so nothing is taken. On an open
        // endpoint that is a fault: its class submits only to an idle endpoint
        // (`usb.DeviceInterface.ep_open`). EP0 is exempt: a new SETUP makes whatever it still
        // held obsolete.
        if (ep_num != .ep0 and self.in_busy[i]) {
            if (itf.opened.contains(.in(ep_num))) return self.submission_fault(ep_num);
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
        // Not after a stop: the peripheral is disabled.
        defer if (was_low_power and self.power == .connected) self.enter_low_power();
        if (peripherals.USBD.EVENTS_USBRESET.raw != 0) {
            itf.revoke(.unavailable);
            return 0;
        }
        if (builtin.is_test) testing.after_register_access(.writev_reset_checked);
        if (ep_num != .ep0 and peripherals.USBD.EPINEN.raw &
            (@as(u32, 1) << @backingInt(ep_num)) == 0)
        {
            // An open endpoint is enabled until a reset, which disables every data endpoint
            // (nRF52840 PS v1.11, USBD, "USB reset"). One can latch after the check above, so
            // a disabled endpoint is a fault only while no reset is latched.
            if (peripherals.USBD.EVENTS_USBRESET.raw != 0) {
                itf.revoke(.unavailable);
                return 0;
            }
            if (itf.opened.contains(.in(ep_num))) return self.submission_fault(ep_num);
            return 0;
        }
        // A missing END has reset the system (`quarantine`).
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

    /// An open idle data IN endpoint refused a whole packet: a HAL fault, which stops the
    /// function before the refusal reaches the class (docs/design/usb-device.md, "CDC ACM
    /// terminal sessions", IN acceptance). Its registers are reachable, so the stop is the
    /// healthy one.
    fn submission_fault(self: *Self, ep_num: usb.types.Endpoint.Num) usb.types.PacketLength {
        self.stop_function(false);
        log_fault("ep_writev {t}: an open idle endpoint refused its packet; USB function stopped", .{ep_num});
        return 0;
    }

    /// Stops the whole USB function while its registers can be reached: the pull-up comes off,
    /// the peripheral is disabled and the old configuration's software state is dropped, with
    /// the detach hold and a fresh startup to follow from `poll` (docs/design/usb-device.md,
    /// "Controlled detach when in-place retirement does not qualify" and "Reacquiring the
    /// controller after detach", Nordic). The driver object and, in a BLE image, its HFXO
    /// request are kept. `core_informed`: the caller returns `Detached` to core, which retires
    /// the configuration in software; otherwise the next poll tells core through
    /// `on_bus_reset`, as for a VBUS loss.
    fn stop_function(self: *Self, core_informed: bool) void {
        suspend_io.enable_sof(false);
        self.bus_state = .awake;
        self.teardown();
        self.detach_hold = .waiting_for_disable;
        self.transition_power(.detached);
        self.reset_endpoint_state();
        self.interface.halted = .{};
        self.interface.opened = .{};
        self.interface.isochronous = .{};
        self.configuration_generation +%= 1;
        self.core_stale = !core_informed;
        self.interface.revoke(.detached);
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
        return self.run_easydma(.in, i);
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

    /// Retire the packet still in the hardware OUT slot at a protocol boundary.
    /// The class must separately discard any packet already delivered to it.
    pub fn discard_pending_out(self: *Self, num: usb.types.Endpoint.Num) void {
        const i = @backingInt(num);
        if (i == 0 or i >= NUM_EP or !self.endpoints_ready()) return;
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled and !self.dma.faulted) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        if (self.dma.faulted) return;

        const regs = peripherals.USBD;
        if (regs.EVENTS_USBRESET.raw != 0) return;
        const was_low_power = self.low_power;
        if (was_low_power and !self.leave_low_power()) return;
        defer if (was_low_power and !bus_active()) self.enter_low_power();

        const bit = @as(u32, 1) << (16 + @as(u5, i));
        if (!self.out.waiting[i] and regs.EPDATASTATUS.raw & bit == 0) return;
        self.out.waiting[i] = false;
        regs.EPDATASTATUS.write_raw(bit);
        // nRF52840 Product Specification v1.11, USBD, Bulk and interrupt OUT
        // transaction: writing SIZE.EPOUT releases the slot for the next packet.
        // Preserve the data toggle and the class driver's listen state.
        regs.SIZE.EPOUT[i].write_raw(0);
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
            // over; outside such a data stage, or for a request this port no longer owns,
            // nothing is let in.
            if (!self.ep0_owned) return;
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
        return update_enable(regs, "EPOUTEN", mask, enable);
    }

    /// Writes the endpoints of `mask` on or off in `regs.EPINEN` or `regs.EPOUTEN` (`field`).
    fn update_enable(regs: anytype, comptime field: []const u8, mask: u32, enable: bool) error{Unavailable}!void {
        const current = @field(regs, field).raw;
        if (regs.EVENTS_USBRESET.raw != 0) return error.Unavailable;
        @field(regs, field).write_raw(if (enable) current | mask else current & ~mask);
        if (regs.EVENTS_USBRESET.raw != 0) {
            // nRF52840 PS, USBD "USB reset": reset disables all data endpoints.
            // Restore that state if reset raced the read-modify-write itself.
            @field(regs, field).write_raw(1);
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
        // EP0 is configured only while no request owns it: its packet size decides where a
        // dispatched control transfer's stages end (docs/design/usb-device.md, "EP0 stale
        // arms", entry points).
        if (ep.num == .ep0 and self.ep0_owned) return;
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
        if (microzig.options.hal.usb_track_dtr) self.cdc_dtr = .empty;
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
        if (builtin.is_test) testing.after_register_access(.close_all_disarmed);
        // A transaction on the wire at the disable or the disarm still completes, and its
        // status bit latches within `retire_guard_cycles`; cleared before then, it would be
        // reported to the next configuration (docs/design/usb-device.md, "Nordic guard on
        // reconfiguration"). One wait covers every endpoint. Every turn takes at least a
        // cycle, so a counter that does not run still waits the guard out.
        wait_cycles(retire_guard_cycles) catch {};
        peripherals.USBD.EPDATASTATUS.write_raw(0xFFFEFFFE);
        if (builtin.is_test) testing.after_register_access(.close_all_cleared);
        self.in_busy = @splat(false);
        self.in_pending = @splat(null);
        self.out = .{};
    }

    /// `usb.DeviceInterface.VTable.ep_retire`, in place (docs/design/usb-device.md, "CDC ACM
    /// terminal sessions", Controller retirement and fault actions, Nordic). Called from SETUP
    /// dispatch in `poll`, which has left low power. A bus reset or VBUS loss latched at any
    /// step returns `Unavailable` and leaves the event to the next poll; an endpoint whose
    /// transfers the fence cannot account for stops the function and returns `Detached`.
    fn ep_retire(itf: *usb.DeviceInterface, ep: usb.types.Endpoint, replacement_out_len: ?usb.types.PacketLength) usb.DeviceInterface.RetireError!void {
        const self: *Self = @fieldParentPtr("interface", itf);
        std.debug.assert(self.power == .connected and !self.low_power and !self.dma.faulted);
        // Like `ep_listen`, the endpoint takes a whole packet whatever length is asked for.
        _ = replacement_out_len;
        const was_enabled = cpu.interrupt.is_enabled(.USBD);
        defer if (was_enabled) cpu.interrupt.enable(.USBD);
        usbd_interrupt_off();
        const i: u3 = @intCast(@backingInt(ep.num));
        const halted = itf.halted.contains(ep);
        return switch (ep.dir) {
            .out => self.retire_out(i, halted),
            .in => self.retire_in(i, halted),
        };
    }

    /// A bus reset or VBUS loss wins over a retirement at every step: the configuration it
    /// retires is gone (docs/design/usb-device.md, "Exiting a revoked SETUP").
    fn retire_check() usb.DeviceInterface.RetireError!void {
        if (peripherals.USBD.EVENTS_USBRESET.raw != 0 or power_regs.EVENTS_USBREMOVED.raw != 0)
            return error.Unavailable;
    }

    /// Retires OUT endpoint `i`: what the HAL copied or noted, the packet in the hardware slot
    /// and one that lands while the endpoint is fenced, then publishes one empty listen. The
    /// fence reuses `clear_out_halt`'s gating without its DATA0 or its UnStall: the endpoint
    /// keeps its toggle and its halt.
    ///
    /// With EPOUTEN off the endpoint takes no further token (nRF52840 PS v1.11 §6.35.10), but
    /// a packet already in flight still lands (`retire_guard_cycles`). After the guard the slot
    /// is released (SIZE.EPOUT, §6.35.10.2) and the status read again for a packet that came
    /// later still. The toggle, read as nrfx's `nrf_usbd_dtoggle_get` does, accounts for what
    /// landed: each new packet moves it once. A toggle that moved with no packet to show for
    /// it, or two packets through a disabled endpoint, leave ownership unknown, and the
    /// function is stopped.
    fn retire_out(self: *Self, i: u3, halted: bool) usb.DeviceInterface.RetireError!void {
        const regs = peripherals.USBD;
        const mask = @as(u32, 1) << i;
        const status = mask << 16;
        const ep: usb.types.Endpoint = .out(@fromBackingInt(i));
        if (builtin.is_test) testing.after_register_access(.retire_out_entered);
        try retire_check();
        const was_enabled = regs.EPOUTEN.raw & mask != 0;
        // A packet already latched before the toggle is read has moved it already.
        const latched = regs.EPDATASTATUS.raw & status != 0;
        const toggle = read_data_toggle(ep);
        try update_enable(regs, "EPOUTEN", mask, false);
        if (builtin.is_test) testing.after_register_access(.retire_out_disabled);
        // Every turn takes at least a cycle, so a counter that does not run still waits the
        // guard out.
        wait_cycles(retire_guard_cycles) catch {};
        if (builtin.is_test) testing.after_register_access(.retire_out_guarded);
        try retire_check();

        var landed: u2 = 0;
        if (regs.EPDATASTATUS.raw & status != 0) {
            regs.EPDATASTATUS.write_raw(status); // W1C
            if (!latched) landed += 1;
        }
        regs.EVENTS_ENDEPOUT[i].write_raw(0);
        regs.SIZE.EPOUT[i].write_raw(0);
        if (builtin.is_test) testing.after_register_access(.retire_out_released);
        if (regs.EPDATASTATUS.raw & status != 0) {
            regs.EPDATASTATUS.write_raw(status); // W1C
            regs.SIZE.EPOUT[i].write_raw(0);
            landed += 1;
        }
        const moved = read_data_toggle(ep) != toggle;
        if (landed > 1 or (moved and landed == 0)) {
            // A reset latched since the last check makes these reads no evidence of a fault.
            try retire_check();
            return self.retire_fault(ep);
        }

        try retire_check();
        self.out.forget(i);
        self.out_len[i] = 0;
        // Whether EPOUTEN keeps a STALL across off and on is not documented; write it again.
        if (halted) write_endpoint_stall(ep, true);
        try update_enable(regs, "EPOUTEN", mask, was_enabled);
        _ = self.out.listen(i);
        if (builtin.is_test) testing.after_register_access(.retire_out_published);
        try retire_check();
    }

    /// Retires IN endpoint `i`: a packet the HAL deferred, a zero-length one included, and
    /// one loaded into the endpoint (docs/design/usb-device.md, "Nordic IN retirement guard").
    /// nrfx's disarm (`errata.disarm_in`) makes later IN tokens get NAK, with EPINEN left on:
    /// EPINEN off and on alone left the old packet to be sent in most trials, and a pending
    /// read on a disabled endpoint can fail as stalled (observed on nRF52840). A transaction
    /// already on the wire at the disarm still completes, so the status is read only after
    /// `retire_guard_cycles`. A packet the host took before then has moved the toggle once;
    /// only its completion is dropped. An ACK seen after that bound leaves ownership unknown and
    /// stops the function. DTOGGLE is not written, and a halt is kept.
    fn retire_in(self: *Self, i: u3, halted: bool) usb.DeviceInterface.RetireError!void {
        const regs = peripherals.USBD;
        const mask = @as(u32, 1) << i;
        const ep: usb.types.Endpoint = .in(@fromBackingInt(i));
        if (builtin.is_test) testing.after_register_access(.retire_in_entered);
        try retire_check();
        // `poll` would load it after this SETUP.
        self.in_pending[i] = null;
        errata.disarm_in(i);
        if (builtin.is_test) testing.after_register_access(.retire_in_disarmed);
        // Every turn takes at least a cycle, so a counter that does not run still waits the
        // guard out.
        wait_cycles(retire_guard_cycles) catch {};
        if (builtin.is_test) testing.after_register_access(.retire_in_guarded);
        try retire_check();
        // EPINn is bit n: an ACK that came before the disarm or during the guard. Its toggle
        // has moved; only its completion is dropped.
        if (regs.EPDATASTATUS.raw & mask != 0) regs.EPDATASTATUS.write_raw(mask); // W1C
        regs.EVENTS_ENDEPIN[i].write_raw(0);
        if (builtin.is_test) testing.after_register_access(.retire_in_cleared);
        if (regs.EPDATASTATUS.raw & mask != 0) {
            // An ACK later than the guard: the next one could land after a new load and be
            // taken as its completion. A reset latched since the last check makes this read no
            // evidence of a fault.
            try retire_check();
            return self.retire_fault(ep);
        }
        self.in_busy[i] = false;
        // Whether the disarm keeps a STALL is not documented; write it again.
        if (halted) write_endpoint_stall(ep, true);
        if (builtin.is_test) testing.after_register_access(.retire_in_published);
        try retire_check();
    }

    /// The fence could not account for what the endpoint did: stop the function before
    /// anything else (docs/design/usb-device.md, "Controller retirement and fault actions").
    fn retire_fault(self: *Self, ep: usb.types.Endpoint) usb.DeviceInterface.RetireError {
        self.stop_function(true);
        log_fault("retiring {t} {t}: a transfer the fence cannot account for; USB function stopped", .{ ep.num, ep.dir });
        return error.Detached;
    }

    /// The endpoint's data toggle: selected with Nop, which leaves it as it is, then read, as
    /// nrfx's `nrf_usbd_dtoggle_get` does (v4.7.1, hal/nrf_usbd.h). VALUE is bits 8 and 9
    /// (mdk/nrf52840_bitfields.h, USBD_DTOGGLE_VALUE_Pos and USBD_DTOGGLE_VALUE_Msk).
    fn read_data_toggle(ep: usb.types.Endpoint) u32 {
        const regs = peripherals.USBD;
        regs.DTOGGLE.write_raw(select_endpoint(ep));
        return regs.DTOGGLE.raw >> 8 & 0x3;
    }

    /// No-op: the peripheral handles this. It takes the address from the SET_ADDRESS
    /// transfer, which it also completes without the software (see `ep0.Control.set_address`).
    fn set_address(_: *usb.DeviceInterface, _: u7) void {}
};

pub const testing = if (builtin.is_test) struct {
    pub const detach_hold_ticks = DETACH_HOLD_TICKS;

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
        /// After the guard of an EP0 task has passed, before the task is written.
        ep0_guard_passed,
        ep0_task_write,
        /// Before each turn of an EP0 confirm's reads (`ep0_confirm`, `wait_ep0_in`).
        ep0_confirm_turn,
        /// After a confirm has read the latched request and found it is to be stalled, before
        /// the TASKS_EP0STALL write (`ep0_watch`).
        ep0_request_checked,
        /// After `wait_ep0_in` has seen and cleared ENDEPIN[0].
        ep0_in_end,
        /// After an EP0 action has left its masked section.
        ep0_section_left,
        out_irq_restored,
        enable_prepared,
        enable_workaround_completed,
        regulator_ready_read,
        /// The steps of an OUT retirement (`USBD.retire_out`), in order: entered, before its
        /// first check; EPOUTEN written off; the guard waited out; SIZE.EPOUT released; the
        /// empty listen published.
        retire_out_entered,
        retire_out_disabled,
        retire_out_guarded,
        retire_out_released,
        retire_out_published,
        /// The steps of an IN retirement (`USBD.retire_in`): entered; the loaded packet
        /// disarmed; the guard waited out, before its check; the status and end event cleared,
        /// before the status is read again; the idle endpoint published.
        retire_in_entered,
        retire_in_disarmed,
        retire_in_guarded,
        retire_in_cleared,
        retire_in_published,
        /// The steps of a reconfiguration (`USBD.ep_close_all`): every data endpoint disabled
        /// and every IN endpoint disarmed, before the guard; the status cleared after it.
        close_all_disarmed,
        close_all_cleared,
        /// After `ep_writev` has found no reset latched on the awake peripheral, before it
        /// reads EPINEN.
        writev_reset_checked,
        /// After poll's reset branch has cleared EVENTS_USBRESET, before `reset`.
        usb_reset_cleared,
    };
    pub var on_register_access: ?*const fn (RegisterAccess) void = null;

    fn after_register_access(access: RegisterAccess) void {
        if (on_register_access) |notify| notify(access);
    }

    const Ep0Recorder = struct {
        resets: usize = 0,
        last_request: ?u8 = null,
        setups: usize = 0,
        in_packets: usize = 0,
        out_packets: usize = 0,

        pub fn on_bus_reset(self: *@This(), _: *usb.DeviceInterface) void {
            self.resets += 1;
        }
        pub fn on_setup_req(self: *@This(), _: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
            self.last_request = setup.request;
            self.setups += 1;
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
        var storage = usb.drivers.CDC.Runtime.initial_alloc(usb.drivers.CDC.Alloc(64));
        ctl.cdc.init_with_alloc(.{}, &cdc_desc, &dev.interface, &storage);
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
            var storage = usb.drivers.CDC.Runtime.initial_alloc(usb.drivers.CDC.Alloc(64));
            ctl.cdc.init_with_alloc(.{}, &cdc_desc, &dev.interface, &storage);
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
        .{ .serial = usb.drivers.CDC{}, .second = usb.drivers.CDC{} },
    )});

    /// What a retirement test makes the hardware do at a `RegisterAccess` step.
    pub const Injection = enum {
        /// The host resets the bus.
        usb_reset,
        /// The host's OUT packet in flight at the fence lands: the slot fills, the endpoint's
        /// EPDATASTATUS bit latches and its toggle flips.
        late_out,
        /// The host ACKs the loaded IN packet: its EPDATASTATUS bit latches and the toggle flips.
        in_ack,
        /// The OUT toggle flips with no packet to show for it.
        out_toggle,
        /// The host resets the bus, after the OUT toggle flipped with no packet to show for it.
        usb_reset_after_out_toggle,
    };
    pub var inject: Injection = .usb_reset;
    /// The steps to inject at; empty for none.
    pub var inject_at: []const RegisterAccess = &.{};
    pub var inject_ep: u3 = 0;
    pub var injections: usize = 0;

    pub fn inject_on_access(access: RegisterAccess) void {
        if (std.mem.indexOfScalar(RegisterAccess, inject_at, access) == null) return;
        injections += 1;
        const regs = peripherals.USBD;
        const n = inject_ep;
        switch (inject) {
            .usb_reset => regs.EVENTS_USBRESET.raw = 1,
            .late_out => {
                regs.SIZE.EPOUT[n].raw = 5;
                regs.EPDATASTATUS.raw |= @as(u32, 1) << (16 + @as(u5, n));
                regs.EVENTS_EPDATA.raw = 1;
                microzig.testing_io.flip_toggle(n);
            },
            .in_ack => {
                regs.EPDATASTATUS.raw |= @as(u32, 1) << n;
                regs.EVENTS_EPDATA.raw = 1;
                microzig.testing_io.flip_toggle(0x80 | @as(u8, n));
            },
            .out_toggle => microzig.testing_io.flip_toggle(n),
            .usb_reset_after_out_toggle => {
                microzig.testing_io.flip_toggle(n);
                regs.EVENTS_USBRESET.raw = 1;
            },
        }
    }

    pub fn stop_injecting() void {
        on_register_access = null;
        inject_at = &.{};
        injections = 0;
    }

    /// The core controller with one CDC function, which can latch a bus reset when an IN
    /// completion reaches it.
    pub const SessionController = struct {
        inner: ConfigurationController = .init,
        reset_on_in: bool = false,
        /// Data IN completions reported to core.
        in_completions: usize = 0,
        /// Data OUT packets reported to core.
        out_completions: usize = 0,

        pub fn on_bus_reset(ctl: *@This(), itf: *usb.DeviceInterface) void {
            ctl.inner.on_bus_reset(itf);
        }
        pub fn on_setup_req(ctl: *@This(), itf: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
            ctl.inner.on_setup_req(itf, setup);
        }
        pub fn on_buffer(ctl: *@This(), itf: *usb.DeviceInterface, comptime ep: usb.types.Endpoint) void {
            if (ep.num != .ep0) switch (ep.dir) {
                .in => ctl.in_completions += 1,
                .out => ctl.out_completions += 1,
            };
            if (ctl.reset_on_in and ep.dir == .in and ep.num != .ep0)
                peripherals.USBD.EVENTS_USBRESET.raw = 1;
            ctl.inner.on_buffer(itf, ep);
        }
    };

    /// A connected port and a CDC function selected by the host through `poll`, with SETUP
    /// packets written to the SETUP registers as the host would send them. Not movable once
    /// configured: the controller holds the port's interface.
    pub const CDC_Bench = struct {
        dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected },
        ctl: SessionController = .{},

        pub fn configure(b: *CDC_Bench) !*usb.drivers.CDC.Runtime {
            setup(0x00, @backingInt(usb.types.SetupRequest.set_configuration), 1, 0);
            b.dev.poll(&b.ctl);
            peripherals.USBD.TASKS_EP0STATUS.raw = 0;
            return b.serial() orelse error.ExpectedConfiguration;
        }

        /// Polls a detached port through its hold, enable, READY and regulator to connected.
        pub fn reattach(b: *CDC_Bench) !void {
            const regs = peripherals.USBD;
            b.dev.poll(&b.ctl);
            microzig.testing_io.rtc_ticks +%= DETACH_HOLD_TICKS;
            b.dev.poll(&b.ctl);
            if (b.dev.power != .enabling) return error.ExpectedEnabling;
            regs.EVENTCAUSE.raw = CAUSE_READY;
            b.dev.poll(&b.ctl);
            b.dev.poll(&b.ctl);
            if (b.dev.power != .connected) return error.ExpectedConnected;
        }

        pub fn serial(b: *CDC_Bench) ?*usb.drivers.CDC.Runtime {
            return &(b.ctl.inner.drivers() orelse return null).serial;
        }

        pub fn in_num(b: *CDC_Bench) u3 {
            return @intCast(@backingInt(b.serial().?.descriptor.ep_in.endpoint.num));
        }

        pub fn out_num(b: *CDC_Bench) u3 {
            return @intCast(@backingInt(b.serial().?.descriptor.ep_out.endpoint.num));
        }

        /// SET_CONTROL_LINE_STATE with DTR at `dtr` (CDC PSTN 1.2, §6.3.12), dispatched by a poll.
        pub fn line_state(b: *CDC_Bench, dtr: bool) void {
            setup(0x21, 0x22, @intFromBool(dtr), b.serial().?.descriptor.itf_notifi.interface_number);
            b.dev.poll(&b.ctl);
        }

        fn setup(request_type: u8, request: u8, value: u16, index: u16) void {
            const regs = peripherals.USBD;
            regs.BMREQUESTTYPE.raw = request_type;
            regs.BREQUEST.raw = request;
            regs.WVALUEL.raw = value & 0xFF;
            regs.WVALUEH.raw = value >> 8;
            regs.WINDEXL.raw = index & 0xFF;
            regs.WINDEXH.raw = index >> 8;
            regs.WLENGTHL.raw = 0;
            regs.WLENGTHH.raw = 0;
            regs.EVENTS_EP0SETUP.raw = 1;
        }
    };

    /// The selector and data words of nrfx's IN disarm (`hal/usbd/errata.zig:disarm_in`).
    pub fn disarm_words() struct { *volatile u32, *volatile u32 } {
        const base = @intFromPtr(peripherals.USBD);
        return .{ @ptrFromInt(base + 0x800), @ptrFromInt(base + 0x804) };
    }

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

    pub fn accepted_line_state() !void {
        const io = microzig.testing_io;
        io.reset();
        defer io.reset();
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        var ctl: ConfigurationController = .init;
        const regs = peripherals.USBD;
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        const serial = &(ctl.drivers() orelse return error.ExpectedConfiguration).serial;

        regs.BMREQUESTTYPE.raw = 0x21;
        regs.BREQUEST.raw = @backingInt(usb.drivers.CDC.ManagementRequestType.SetControlLineState);
        const Case = struct { index: u8, value: u8, stalls: usize, open: bool, generation: u32 };
        for ([_]Case{
            .{ .index = 0xff, .value = 1, .stalls = 1, .open = false, .generation = 0 },
            .{ .index = 0, .value = 1, .stalls = 0, .open = true, .generation = 1 },
            .{ .index = 0xff, .value = 0, .stalls = 1, .open = true, .generation = 1 },
            .{ .index = 0, .value = 0, .stalls = 0, .open = false, .generation = 1 },
            .{ .index = 0, .value = 1, .stalls = 0, .open = true, .generation = 2 },
        }) |case| {
            const stalls_before = io.ep0_stall_writes;
            regs.WINDEXL.raw = case.index;
            regs.WVALUEL.raw = case.value;
            regs.EVENTS_EP0SETUP.raw = 1;
            dev.poll(&ctl);
            try std.testing.expectEqual(case.stalls, io.ep0_stall_writes - stalls_before);
            try std.testing.expectEqual(case.open, serial.dtr);
            try std.testing.expectEqual(case.open, dev.terminal_open());
            try std.testing.expectEqual(case.generation, dev.get_terminal_generation());
        }
    }

    pub fn dtr_across_interfaces() !void {
        const io = microzig.testing_io;
        io.reset();
        defer io.reset();
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        var ctl: ConfigurationController = .init;
        const regs = peripherals.USBD;
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        const drivers = ctl.drivers() orelse return error.ExpectedConfiguration;

        regs.BMREQUESTTYPE.raw = 0x21;
        regs.BREQUEST.raw = @backingInt(usb.drivers.CDC.ManagementRequestType.SetControlLineState);
        const Case = struct { index: u8, value: u8, first: bool, second: bool, generation: u32 };
        for ([_]Case{
            .{ .index = 0, .value = 1, .first = true, .second = false, .generation = 1 },
            .{ .index = 2, .value = 1, .first = true, .second = true, .generation = 2 },
            .{ .index = 2, .value = 3, .first = true, .second = true, .generation = 2 },
            .{ .index = 2, .value = 2, .first = true, .second = false, .generation = 2 },
            .{ .index = 0, .value = 0, .first = false, .second = false, .generation = 2 },
            .{ .index = 2, .value = 1, .first = false, .second = true, .generation = 3 },
            .{ .index = 0, .value = 1, .first = true, .second = true, .generation = 4 },
            .{ .index = 0, .value = 0, .first = false, .second = true, .generation = 4 },
        }) |case| {
            regs.WINDEXL.raw = case.index;
            regs.WVALUEL.raw = case.value;
            regs.EVENTS_EP0SETUP.raw = 1;
            dev.poll(&ctl);
            try std.testing.expectEqual(case.first, drivers.serial.dtr);
            try std.testing.expectEqual(case.second, drivers.second.dtr);
            try std.testing.expectEqual(case.first or case.second, dev.terminal_open());
            try std.testing.expectEqual(case.generation, dev.get_terminal_generation());
        }

        // Reselecting clears the old configuration's lines, without resetting the count.
        regs.BMREQUESTTYPE.raw = 0;
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        try std.testing.expect(!dev.terminal_open());
        try std.testing.expectEqual(4, dev.get_terminal_generation());
    }

    /// A VBUS detach ends the terminal session with its configuration: the host's next
    /// selection starts a fresh CDC function in Initial, DTR low, on a new configuration
    /// generation.
    pub fn session_across_detach() !void {
        suspend_io.reset();
        defer suspend_io.reset();
        var b: CDC_Bench = .{};
        var serial = try b.configure();
        b.line_state(true);
        b.line_state(false);
        const closed = serial.session();
        try std.testing.expectEqual(.closed, closed.phase);
        try std.testing.expect(!closed.dtr);
        const generation = b.dev.get_configuration_generation();

        peripherals.POWER.EVENTS_USBREMOVED.raw = 1;
        b.dev.poll(&b.ctl);
        try std.testing.expectEqual(.detached, b.dev.power);
        try std.testing.expect(b.serial() == null);

        // The port reattaches after its hold, and the host enumerates it again.
        try b.reattach();
        serial = try b.configure();
        const fresh = serial.session();
        try std.testing.expectEqual(.initial, fresh.phase);
        try std.testing.expect(!fresh.dtr);
        try std.testing.expect(fresh.tx_idle);
        try std.testing.expect(b.dev.get_configuration_generation() != generation);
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
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .ep0_owned = true };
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
        try std.testing.expectEqual(0, io.ep0_stall_writes);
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

    io.rtc_ticks += DETACH_HOLD_TICKS;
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
    io.rtc_ticks = DETACH_HOLD_TICKS;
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
        microzig.testing_io.rtc_ticks = DETACH_HOLD_TICKS;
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
        microzig.testing_io.rtc_ticks +%= DETACH_HOLD_TICKS;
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

test "poll holds the pull-up off for the detach hold after disable completes, across an RTC wrap" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    io.reset();
    defer power_regs.* = .{};
    peripherals.CLOCK.HFCLKSTAT.raw = HFCLK_XTAL_RUNNING;
    defer peripherals.CLOCK.HFCLKSTAT.raw = 0;
    var dev = USBD.init();
    var ctl: testing.ConfigurationController = .init;

    dev.poll(&ctl);
    io.rtc_ticks = DETACH_HOLD_TICKS;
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
    io.rtc_ticks = DETACH_HOLD_TICKS + 1;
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

    io.rtc_ticks = DETACH_HOLD_TICKS - 2;
    dev.poll(&ctl);
    try std.testing.expectEqual(0, regs.ENABLE.raw);
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);

    io.rtc_ticks = DETACH_HOLD_TICKS - 1;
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
        microzig.testing_io.rtc_ticks = DETACH_HOLD_TICKS;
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
            microzig.testing_io.rtc_ticks +%= DETACH_HOLD_TICKS;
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
        microzig.testing_io.rtc_ticks = DETACH_HOLD_TICKS;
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
            var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .ep0_owned = true };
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
            // An EP0 IN load is confirmed: a SETUP seen after its write is stalled and
            // refused, a reset only ends the watch. EP0 OUT keeps the guard alone.
            const stalled = dir == .in and case.event == &regs.EVENTS_EP0SETUP;
            try std.testing.expectEqual(@as(usize, @intFromBool(stalled)), io.ep0_stall_writes);
            try std.testing.expectEqual(io.ep0_stall_writes, io.ep0_stall_writes_masked);
            try std.testing.expectEqual(stalled, dev.refused);
            try std.testing.expect(!io.masked);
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
    // The latched request has no data stage and is not SET_ADDRESS. It may have taken the
    // status task, so the confirm stalls it and poll does not dispatch it.
    try std.testing.expectEqual(1, microzig.testing_io.ep0_stall_writes);
    try std.testing.expect(dev.refused);
    dev.poll(&ctl);
    try std.testing.expectEqual(null, ctl.last_request);
    try std.testing.expectEqual(0, ctl.in_packets);
}

/// Places a SETUP or a reset at one boundary of an EP0 action, through
/// `testing.on_register_access`, and records where the confirm stood. The tests below stop
/// the cycle counter, so the confirm waits end by turns.
const Ep0Race = struct {
    const Event = enum { setup, reset };
    const Boundary = enum {
        none,
        /// Before the guard's reads (for an EP0 IN load: at the anomaly 199 pre-DMA write).
        before_guard,
        /// After the guard, before the task is written.
        guard_passed,
        /// Right after the task write.
        task_write,
        /// At turn `at_turn` of the confirm's reads (for EP0 IN: of the END wait and the
        /// confirm after END together).
        confirm,
        /// Right after `wait_ep0_in` has seen ENDEPIN[0].
        in_end,
        /// After the action has left its masked section.
        after_confirm,
    };

    var boundary: Boundary = .none;
    var event: Event = .setup;
    var at_turn: usize = 0;
    /// The SETUP registers the event latches, if it is a SETUP.
    var latch: ep0.Setup = .{ .request_type = 0x80, .request = 6, .length = 18 };
    /// A request without a data stage, and not SET_ADDRESS: SET_CONFIGURATION. A confirm
    /// refuses it like any other request.
    const no_data: ep0.Setup = .{ .request_type = 0x00, .request = 9, .length = 0 };
    /// SET_ADDRESS, which the peripheral answers by itself after any task.
    const set_address: ep0.Setup = .{ .request_type = 0x00, .request = 5, .length = 0 };
    /// The turn at which the mock's EP0 IN EasyDMA ends; 0 for never.
    var end_at_turn: usize = 0;
    var turns: usize = 0;
    var turns_at_end: ?usize = null;
    var turns_at_unmask: ?usize = null;
    var stalls_at_dma_end: ?usize = null;
    var fired = false;
    /// Whether PRIMASK was set when the confirm had checked the latched request and was about
    /// to write the STALL (`ep0_request_checked`); null if it never got there.
    var masked_at_check: ?bool = null;
    /// Models an interrupt between that check and the STALL write: one can run there only with
    /// PRIMASK clear, and while it runs a SET_ADDRESS replaces the latched request.
    var set_address_in_interrupt = false;

    fn arm(b: Boundary, e: Event) void {
        boundary = b;
        event = e;
        at_turn = 0;
        latch = .{ .request_type = 0x80, .request = 6, .length = 18 };
        end_at_turn = 0;
        turns = 0;
        turns_at_end = null;
        turns_at_unmask = null;
        stalls_at_dma_end = null;
        fired = false;
        masked_at_check = null;
        set_address_in_interrupt = false;
        testing.on_register_access = hook;
    }

    fn fire() void {
        if (fired) return;
        fired = true;
        const regs = peripherals.USBD;
        switch (event) {
            .setup => {
                regs.BMREQUESTTYPE.raw = latch.request_type;
                regs.BREQUEST.raw = latch.request;
                regs.WLENGTHL.raw = latch.length & 0xff;
                regs.WLENGTHH.raw = latch.length >> 8;
                regs.EVENTS_EP0SETUP.raw = 1;
            },
            .reset => regs.EVENTS_USBRESET.raw = 1,
        }
    }

    fn hook(access: testing.RegisterAccess) void {
        switch (access) {
            .ep0_confirm_turn => {
                turns += 1;
                if (end_at_turn != 0 and turns == end_at_turn) peripherals.USBD.EVENTS_ENDEPIN[0].raw = 1;
                if (boundary == .confirm and turns == at_turn) fire();
            },
            .ep0_in_end => {
                turns_at_end = turns;
                if (boundary == .in_end) fire();
            },
            .ep0_section_left => {
                if (turns_at_unmask == null) turns_at_unmask = turns;
                if (boundary == .after_confirm) fire();
            },
            .dma_begin => if (boundary == .before_guard) fire(),
            .dma_end => stalls_at_dma_end = microzig.testing_io.ep0_stall_writes,
            .ep0_guard_passed => if (boundary == .guard_passed) fire(),
            .ep0_task_write => if (boundary == .task_write) fire(),
            .ep0_request_checked => {
                const masked = microzig.testing_io.masked;
                if (masked_at_check == null) masked_at_check = masked;
                if (set_address_in_interrupt and !masked) {
                    peripherals.USBD.BMREQUESTTYPE.raw = set_address.request_type;
                    peripherals.USBD.BREQUEST.raw = set_address.request;
                    peripherals.USBD.WLENGTHL.raw = 0;
                    peripherals.USBD.WLENGTHH.raw = 0;
                }
            },
            else => {},
        }
    }

    /// A clean device for one case, with the counter stopped.
    fn start() USBD {
        suspend_io.reset();
        suspend_io.counter_running = false;
        return .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .ep0_owned = true };
    }
};

test "EP0 stage task stalls a SETUP that appears during its confirm" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    const confirm_turn = ep0_confirm_cycles / 2;
    for ([_]ep0.Action{ .rcvout, .status, .stall }) |action| {
        for ([_]Ep0Race.Event{ .setup, .reset }) |event| {
            for ([_]bool{ false, true }) |no_data| {
                for ([_]Ep0Race.Boundary{ .before_guard, .guard_passed, .task_write, .confirm, .after_confirm }) |boundary| {
                    var dev = Ep0Race.start();
                    Ep0Race.arm(boundary, event);
                    Ep0Race.at_turn = confirm_turn;
                    if (no_data) Ep0Race.latch = Ep0Race.no_data;
                    if (boundary == .before_guard) Ep0Race.fire();
                    dev.ep0_trigger(action);

                    const written = boundary != .before_guard;
                    // A SETUP seen after the write is stalled at once and refused, with or
                    // without a data stage; a reset, or a SETUP after the confirm, is left to
                    // the next guard and to poll.
                    const stalled = written and event == .setup and boundary != .after_confirm;
                    switch (action) {
                        .rcvout => try std.testing.expectEqual(@intFromBool(written), regs.TASKS_EP0RCVOUT.raw),
                        .status => try std.testing.expectEqual(@intFromBool(written), regs.TASKS_EP0STATUS.raw),
                        else => {},
                    }
                    const task_stalls: usize = @intFromBool(action == .stall and written);
                    try std.testing.expectEqual(task_stalls + @intFromBool(stalled), io.ep0_stall_writes);
                    try std.testing.expectEqual(io.ep0_stall_writes, io.ep0_stall_writes_masked);
                    try std.testing.expectEqual(stalled, dev.refused);
                    try std.testing.expectEqual(@as(usize, switch (boundary) {
                        .before_guard => 0,
                        .guard_passed, .task_write => 1,
                        .confirm => confirm_turn,
                        else => ep0_confirm_cycles,
                    }), Ep0Race.turns);
                    // Poll owns both events.
                    switch (event) {
                        .setup => try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw),
                        .reset => try std.testing.expectEqual(1, regs.EVENTS_USBRESET.raw),
                    }
                    try std.testing.expect(!io.masked);
                    try std.testing.expectEqual(1, io.sections);
                }
            }
        }
    }
}

test "EP0 status confirm stalls a request with a data stage that appears during it" {
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    const cases = [_]ep0.Setup{
        // GET_DESCRIPTOR and a class control write: the status task gave them no data stage.
        .{ .request_type = 0x80, .request = 6, .length = 18 },
        .{ .request_type = 0x21, .request = 0x20, .length = 7 },
        // SET_CONFIGURATION, a request without data: the host may already have seen the old
        // status task succeed for it, so it is refused rather than run after the fact.
        .{ .request_type = 0x00, .request = 9, .length = 0 },
    };
    for (cases) |case| {
        var dev = Ep0Race.start();
        Ep0Race.arm(.task_write, .setup);
        Ep0Race.latch = case;
        dev.ep0_trigger(.status);
        try std.testing.expectEqual(1, peripherals.USBD.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(1, io.ep0_stall_writes);
        try std.testing.expect(dev.refused);
        try std.testing.expectEqual(1, Ep0Race.turns);
        try std.testing.expect(!io.masked);
    }
}

test "EP0 IN load stalls a SETUP that appears during its EasyDMA or confirm" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    const end_turn = 50;
    const cases = [_]struct { boundary: Ep0Race.Boundary, at_turn: usize = 0 }{
        .{ .boundary = .before_guard },
        .{ .boundary = .guard_passed },
        .{ .boundary = .task_write },
        // During the EasyDMA, and after ENDEPIN[0] inside the confirm.
        .{ .boundary = .confirm, .at_turn = end_turn / 5 },
        .{ .boundary = .in_end },
        .{ .boundary = .confirm, .at_turn = end_turn + ep0_confirm_cycles / 2 },
        .{ .boundary = .after_confirm },
    };
    for ([_]Ep0Race.Event{ .setup, .reset }) |event| {
        for ([_]bool{ false, true }) |no_data| {
            for (cases) |case| {
                var dev = Ep0Race.start();
                dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 255 });
                Ep0Race.arm(case.boundary, event);
                Ep0Race.at_turn = case.at_turn;
                Ep0Race.end_at_turn = end_turn;
                // A no-data request is stalled as any other.
                if (no_data) Ep0Race.latch = Ep0Race.no_data;

                // Every case ends with the event latched, so the post-DMA check drops the load.
                try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{"packet"}));
                try std.testing.expectEqual(255, dev.control.remaining);
                try std.testing.expect(!dev.dma.faulted);

                const written = case.boundary != .before_guard;
                try std.testing.expectEqual(@intFromBool(written), regs.TASKS_STARTEPIN[0].raw);
                const stalled = written and event == .setup and case.boundary != .after_confirm;
                try std.testing.expectEqual(@as(usize, @intFromBool(stalled)), io.ep0_stall_writes);
                try std.testing.expectEqual(io.ep0_stall_writes, io.ep0_stall_writes_masked);
                try std.testing.expectEqual(stalled, dev.refused);
                // A STALL during the EasyDMA comes before `errata.dma_end`, with the anomaly 199
                // workaround still applied; one after ENDEPIN[0] comes after it.
                const before_end = stalled and (case.boundary != .in_end and
                    !(case.boundary == .confirm and case.at_turn > end_turn));
                try std.testing.expectEqual(@as(?usize, @intFromBool(before_end)), Ep0Race.stalls_at_dma_end);

                if (written) {
                    // A STALL or a reset before ENDEPIN[0] ends only the watch: the END wait goes
                    // on, and no confirm follows it.
                    try std.testing.expectEqual(@as(?usize, end_turn), Ep0Race.turns_at_end);
                    try std.testing.expectEqual(@as(usize, switch (case.boundary) {
                        .guard_passed, .task_write => end_turn,
                        .confirm => @max(case.at_turn, end_turn),
                        .in_end => end_turn + 1,
                        else => end_turn + ep0_confirm_cycles,
                    }), Ep0Race.turns);
                } else {
                    try std.testing.expectEqual(0, Ep0Race.turns);
                }
                try std.testing.expect(!io.masked);
                try std.testing.expectEqual(1, io.sections);
            }
        }
    }
}

test "EP0 IN load leaves PRIMASK after its masked bound and goes on watching unmasked" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    const log_level = testing.quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    const late_end = ep0_dma_masked_cycles + 500;

    // A SETUP after the masked bound: checked and stalled in a section entered again for it,
    // then the END wait goes on unmasked.
    {
        var dev = Ep0Race.start();
        dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 255 });
        Ep0Race.arm(.confirm, .setup);
        Ep0Race.at_turn = ep0_dma_masked_cycles + 100;
        Ep0Race.end_at_turn = late_end;
        try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{"packet"}));
        try std.testing.expectEqual(@as(?usize, ep0_dma_masked_cycles), Ep0Race.turns_at_unmask);
        try std.testing.expectEqual(1, io.ep0_stall_writes);
        try std.testing.expectEqual(1, io.ep0_stall_writes_masked);
        try std.testing.expectEqual(@as(?bool, true), Ep0Race.masked_at_check);
        try std.testing.expect(dev.refused);
        try std.testing.expectEqual(late_end, Ep0Race.turns);
        try std.testing.expectEqual(2, io.sections);
        try std.testing.expect(!io.masked);
    }

    // No SETUP: the END comes unmasked, and a masked confirm follows it.
    {
        var dev = Ep0Race.start();
        dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 255 });
        Ep0Race.arm(.none, .setup);
        Ep0Race.end_at_turn = late_end;
        try std.testing.expectEqual(6, USBD.ep_writev(&dev.interface, .ep0, &.{"packet"}));
        try std.testing.expectEqual(late_end + ep0_confirm_cycles, Ep0Race.turns);
        try std.testing.expectEqual(2, io.sections);
        try std.testing.expectEqual(0, io.ep0_stall_writes);
        try std.testing.expect(!dev.refused);
        try std.testing.expect(!io.masked);
    }

    // No END at all: quarantined as before, with the section left.
    {
        var dev = Ep0Race.start();
        dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 255 });
        Ep0Race.arm(.none, .setup);
        try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{"packet"}));
        try std.testing.expect(dev.dma.faulted);
        try std.testing.expectEqual(@as(?usize, null), Ep0Race.stalls_at_dma_end);
        try std.testing.expectEqual(EASYDMA_WAIT_TURNS, Ep0Race.turns);
        try std.testing.expectEqual(1, io.sections);
        try std.testing.expect(!io.masked);
        try std.testing.expectEqual(1, regs.TASKS_STARTEPIN[0].raw);
    }
}

test "every EP0 confirm checks a latched request and writes its STALL with PRIMASK set" {
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    const log_level = testing.quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    const Case = struct { stage: bool = false, at_turn: usize = 0, end_at_turn: usize = 50, sections: usize = 1 };
    const cases = [_]Case{
        // An EP0 IN load: after its masked bound, where the wait runs unmasked; within the
        // bound; and in the confirm after ENDEPIN[0].
        .{ .at_turn = ep0_dma_masked_cycles + 100, .end_at_turn = ep0_dma_masked_cycles + 500, .sections = 2 },
        .{ .at_turn = 10 },
        .{ .at_turn = 50 + ep0_confirm_cycles / 2 },
        // A stage task's confirm.
        .{ .stage = true },
    };
    for (cases) |case| {
        var dev = Ep0Race.start();
        Ep0Race.arm(if (case.stage) .task_write else .confirm, .setup);
        Ep0Race.at_turn = case.at_turn;
        Ep0Race.end_at_turn = case.end_at_turn;
        // An interrupt between the check and the write would let a SET_ADDRESS replace the
        // request the check found to be stalled.
        Ep0Race.set_address_in_interrupt = true;
        if (case.stage) {
            dev.ep0_trigger(.rcvout);
        } else {
            dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 255 });
            try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{"packet"}));
        }
        try std.testing.expectEqual(@as(?bool, true), Ep0Race.masked_at_check);
        try std.testing.expectEqual(1, io.ep0_stall_writes);
        try std.testing.expectEqual(1, io.ep0_stall_writes_masked);
        try std.testing.expectEqual(0, io.ep0_stall_writes_on_set_address);
        try std.testing.expect(dev.refused);
        try std.testing.expectEqual(case.sections, io.sections);
        try std.testing.expect(!io.masked);
    }
}

test "EP0 confirm waits end by cycles, and by turns when the cycle counter stops" {
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    for ([_]bool{ true, false }) |running| {
        var dev = Ep0Race.start();
        suspend_io.counter_running = running;
        Ep0Race.arm(.none, .setup);
        dev.ep0_trigger(.status);
        // The mock's counter advances far more than `ep0_confirm_cycles` per read.
        try std.testing.expectEqual(if (running) 1 else ep0_confirm_cycles, Ep0Race.turns);

        dev = Ep0Race.start();
        suspend_io.counter_running = running;
        dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 255 });
        Ep0Race.arm(.none, .setup);
        Ep0Race.end_at_turn = 5;
        try std.testing.expectEqual(6, USBD.ep_writev(&dev.interface, .ep0, &.{"packet"}));
        // A running counter ends the masked part after one turn, so the END comes
        // unmasked and a masked confirm follows it.
        try std.testing.expectEqual(@as(?usize, if (running) 1 else 5 + ep0_confirm_cycles), Ep0Race.turns_at_unmask);
        try std.testing.expectEqual(if (running) 6 else 5 + ep0_confirm_cycles, Ep0Race.turns);
        try std.testing.expectEqual(@as(usize, if (running) 2 else 1), io.sections);
        try std.testing.expect(!io.masked);
    }
}

test "EP0 OUT copy keeps dropping a superseded result without a STALL" {
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    for ([_]Ep0Race.Event{ .setup, .reset }) |event| {
        for ([_]Ep0Race.Boundary{ .guard_passed, .task_write }) |boundary| {
            var dev = Ep0Race.start();
            io.dma_ready = true;
            io.out_packet = "abc";
            peripherals.USBD.SIZE.EPOUT[0].raw = 3;
            Ep0Race.arm(boundary, event);
            try std.testing.expectEqual(null, dev.easydma_out(0));
            try std.testing.expectEqual(1, peripherals.USBD.TASKS_STARTEPOUT[0].raw);
            try std.testing.expectEqual(0, io.ep0_stall_writes);
            try std.testing.expect(!dev.refused);
            try std.testing.expectEqual(0, io.sections);
            try std.testing.expectEqual(0, Ep0Race.turns);
        }
    }
}

test "poll refuses the request that took over a task and dispatches the next" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    var dev = Ep0Race.start();
    dev.control = .{ .direction = .in, .in_last = true };
    var ctl: testing.Ep0Recorder = .{};

    // The host took the last packet of A; B, a control read, latches after the status task.
    regs.EVENTS_EP0DATADONE.raw = 1;
    Ep0Race.arm(.task_write, .setup);
    Ep0Race.latch = .{ .request_type = 0x80, .request = 0x43, .length = 18 };
    dev.poll(&ctl);
    testing.on_register_access = null;
    try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(1, io.ep0_stall_writes);
    try std.testing.expect(dev.refused);
    try std.testing.expectEqual(0, ctl.in_packets);

    // A stage the stale task let through is dropped with B.
    regs.EVENTS_EP0DATADONE.raw = 1;
    regs.TASKS_EP0STATUS.raw = 0;
    dev.poll(&ctl);
    try std.testing.expectEqual(null, ctl.last_request);
    try std.testing.expect(!dev.refused);
    try std.testing.expectEqual(ep0.Control.refused, dev.control);
    try std.testing.expectEqual(0, regs.EVENTS_EP0SETUP.raw);
    try std.testing.expectEqual(0, regs.EVENTS_EP0DATADONE.raw);
    try std.testing.expectEqual(0, ctl.in_packets);
    try std.testing.expectEqual(2, io.ep0_stall_writes);
    // Nothing answers B afterwards.
    dev.interface.ep_ack(.ep0);
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);

    // C is dispatched as usual.
    regs.BMREQUESTTYPE.raw = 0;
    regs.BREQUEST.raw = 0x44;
    regs.WLENGTHL.raw = 0;
    regs.EVENTS_EP0SETUP.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(@as(?u8, 0x44), ctl.last_request);
    try std.testing.expect(!dev.refused);
    try std.testing.expect(!io.masked);
}

test "poll stalls the latched request when it refuses" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    var dev = Ep0Race.start();
    var ctl: testing.Ep0Recorder = .{};

    // C replaced the refused B before poll came, and D latches during the STALL's own
    // confirm: D is refused in turn.
    dev.refused = true;
    regs.BMREQUESTTYPE.raw = 0x80;
    regs.BREQUEST.raw = 0x45;
    regs.WLENGTHL.raw = 18;
    regs.EVENTS_EP0SETUP.raw = 1;
    Ep0Race.arm(.confirm, .setup);
    Ep0Race.at_turn = 3;
    Ep0Race.latch = .{ .request_type = 0x80, .request = 0x46, .length = 18 };
    dev.poll(&ctl);
    testing.on_register_access = null;
    try std.testing.expectEqual(null, ctl.last_request);
    try std.testing.expectEqual(2, io.ep0_stall_writes);
    try std.testing.expectEqual(2, io.ep0_stall_writes_masked);
    try std.testing.expect(dev.refused);
    try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw);

    dev.poll(&ctl);
    try std.testing.expectEqual(null, ctl.last_request);
    try std.testing.expectEqual(3, io.ep0_stall_writes);
    try std.testing.expect(!dev.refused);

    regs.BREQUEST.raw = 0x47;
    regs.EVENTS_EP0SETUP.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(@as(?u8, 0x47), ctl.last_request);
    try std.testing.expect(!io.masked);
}

test "poll ends a refusal when a newer SETUP supersedes the refused one, and dispatches it" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const Inject = struct {
        fn setup(access: testing.RegisterAccess) void {
            if (access != .setup_snapshot) return;
            regs.BMREQUESTTYPE.raw = 0x80;
            regs.BREQUEST.raw = 0x48;
            regs.EVENTS_EP0SETUP.raw = 1;
        }
    };
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    var dev = Ep0Race.start();
    var ctl: testing.Ep0Recorder = .{};

    // B was refused; C latches while poll reads B's snapshot. C did not meet the refused
    // action: it is neither stalled nor refused.
    dev.refused = true;
    regs.BMREQUESTTYPE.raw = 0x80;
    regs.BREQUEST.raw = 0x45;
    regs.WLENGTHL.raw = 18;
    regs.EVENTS_EP0SETUP.raw = 1;
    testing.on_register_access = Inject.setup;
    dev.poll(&ctl);
    testing.on_register_access = null;
    try std.testing.expectEqual(null, ctl.last_request);
    try std.testing.expectEqual(0, io.ep0_stall_writes);
    try std.testing.expect(!dev.refused);
    try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw);

    dev.poll(&ctl);
    try std.testing.expectEqual(@as(?u8, 0x48), ctl.last_request);
    try std.testing.expect(!dev.refused);
    try std.testing.expect(!io.masked);
}

/// A SET_ADDRESS latches at `boundary` of a stage task's confirm: no EP0STALL beyond the
/// stall task itself, no refusal, and the next poll dispatches it to core and writes nothing.
fn expect_stage_leaves_set_address(action: ep0.Action) !void {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    const confirm_turn = ep0_confirm_cycles / 2;
    for ([_]Ep0Race.Boundary{ .task_write, .confirm }) |boundary| {
        var dev = Ep0Race.start();
        var ctl: testing.Ep0Recorder = .{};
        Ep0Race.arm(boundary, .setup);
        Ep0Race.at_turn = confirm_turn;
        Ep0Race.latch = Ep0Race.set_address;
        dev.ep0_trigger(action);
        testing.on_register_access = null;

        // The SETUP ends the watch, and the only EP0STALL is the stall task itself.
        const task_stalls: usize = @intFromBool(action == .stall);
        try std.testing.expectEqual(task_stalls, io.ep0_stall_writes);
        try std.testing.expect(!dev.refused);
        try std.testing.expectEqual(@as(usize, if (boundary == .task_write) 1 else confirm_turn), Ep0Race.turns);
        try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw);

        dev.poll(&ctl);
        try std.testing.expectEqual(@as(?u8, 5), ctl.last_request);
        try std.testing.expect(dev.control.set_address);
        try std.testing.expect(!dev.refused);
        try std.testing.expectEqual(task_stalls, io.ep0_stall_writes);
        try std.testing.expectEqual(@intFromBool(action == .status), regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(@intFromBool(action == .rcvout), regs.TASKS_EP0RCVOUT.raw);
        try std.testing.expectEqual(1, io.sections);
        try std.testing.expect(!io.masked);
    }
}

test "EP0STATUS confirm leaves a SET_ADDRESS to the peripheral, and poll dispatches it" {
    try expect_stage_leaves_set_address(.status);
}

test "EP0RCVOUT confirm leaves a SET_ADDRESS to the peripheral, and poll dispatches it" {
    try expect_stage_leaves_set_address(.rcvout);
}

test "EP0STALL confirm leaves a SET_ADDRESS to the peripheral, and poll dispatches it" {
    try expect_stage_leaves_set_address(.stall);
}

const SetAddressInCase = struct { boundary: Ep0Race.Boundary, at_turn: usize = 0, end_at_turn: usize = 50 };

/// A SET_ADDRESS latches during an EP0 IN load: no EP0STALL, masked or not, no refusal, and
/// the next poll dispatches it to core and writes nothing.
fn expect_in_load_leaves_set_address(cases: []const SetAddressInCase) !void {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    const log_level = testing.quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    for (cases) |case| {
        var dev = Ep0Race.start();
        var ctl: testing.Ep0Recorder = .{};
        dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 255 });
        Ep0Race.arm(case.boundary, .setup);
        Ep0Race.at_turn = case.at_turn;
        Ep0Race.end_at_turn = case.end_at_turn;
        Ep0Race.latch = Ep0Race.set_address;

        // The post-DMA check drops the load, as for any SETUP.
        try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{"packet"}));
        testing.on_register_access = null;
        try std.testing.expect(!dev.dma.faulted);
        try std.testing.expectEqual(1, regs.TASKS_STARTEPIN[0].raw);
        try std.testing.expectEqual(0, io.ep0_stall_writes);
        try std.testing.expect(!dev.refused);
        try std.testing.expectEqual(@as(?usize, case.end_at_turn), Ep0Race.turns_at_end);
        try std.testing.expect(!io.masked);

        dev.poll(&ctl);
        try std.testing.expectEqual(@as(?u8, 5), ctl.last_request);
        try std.testing.expect(dev.control.set_address);
        try std.testing.expect(!dev.refused);
        try std.testing.expectEqual(0, io.ep0_stall_writes);
        try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
        try std.testing.expect(!io.masked);
    }
}

test "EP0 IN load leaves a SET_ADDRESS to the peripheral during its EasyDMA" {
    try expect_in_load_leaves_set_address(&.{
        .{ .boundary = .task_write },
        // Masked.
        .{ .boundary = .confirm, .at_turn = 10 },
        // After the masked bound, unmasked.
        .{ .boundary = .confirm, .at_turn = ep0_dma_masked_cycles + 100, .end_at_turn = ep0_dma_masked_cycles + 500 },
    });
}

test "EP0 IN load leaves a SET_ADDRESS to the peripheral after END" {
    try expect_in_load_leaves_set_address(&.{
        // At ENDEPIN[0], and inside the confirm after it.
        .{ .boundary = .in_end },
        .{ .boundary = .confirm, .at_turn = 50 + ep0_confirm_cycles / 2 },
    });
}

test "poll dispatches a SET_ADDRESS that replaced a refused request" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    var dev = Ep0Race.start();
    var ctl: testing.Ep0Recorder = .{};
    // A confirm refused B, and SET_ADDRESS replaced B before poll came.
    dev.refused = true;
    regs.BMREQUESTTYPE.raw = 0x00;
    regs.BREQUEST.raw = 5;
    regs.WVALUEL.raw = 7;
    regs.EVENTS_EP0SETUP.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(@as(?u8, 5), ctl.last_request);
    try std.testing.expect(!dev.refused);
    try std.testing.expect(dev.control.set_address);
    try std.testing.expectEqual(0, io.ep0_stall_writes);
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(0, io.sections);
}

test "a SET_ADDRESS with wLength 1 gets no EP0 task for an EP0DATADONE" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    var dev = Ep0Race.start();
    io.dma_ready = true;
    io.out_packet = "\x01";
    var ctl: testing.Ep0Recorder = .{};
    regs.BMREQUESTTYPE.raw = 0x00;
    regs.BREQUEST.raw = 5;
    regs.WLENGTHL.raw = 1;
    regs.EVENTS_EP0SETUP.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(@as(?u8, 5), ctl.last_request);
    try std.testing.expect(dev.control.set_address);

    // The peripheral handles the transfer: nothing is taken out of the endpoint, and no
    // stage is let through or stalled.
    regs.SIZE.EPOUT[0].raw = 1;
    regs.EVENTS_EP0DATADONE.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(0, regs.EVENTS_EP0DATADONE.raw);
    try std.testing.expectEqual(0, regs.TASKS_STARTEPOUT[0].raw);
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(0, regs.TASKS_EP0RCVOUT.raw);
    try std.testing.expectEqual(0, io.ep0_stall_writes);
    try std.testing.expectEqual(0, ctl.out_packets);
    try std.testing.expect(!dev.refused);
}

test "a confirm stalls and refuses request 5 of a class or vendor" {
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    // Only bmRequestType 0x00 makes bRequest 5 SET_ADDRESS. A non-status task, so that no
    // request is served for want of a data stage.
    for ([_]u8{ 0x21, 0x40 }) |request_type| {
        var dev = Ep0Race.start();
        Ep0Race.arm(.task_write, .setup);
        Ep0Race.latch = .{ .request_type = request_type, .request = 5, .length = 0 };
        dev.ep0_trigger(.rcvout);
        testing.on_register_access = null;
        try std.testing.expectEqual(1, io.ep0_stall_writes);
        try std.testing.expect(dev.refused);
    }
}

test "poll refuses a latched request that is not SET_ADDRESS" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    // SET_CONFIGURATION (0x00, 9) and request 5 of a class (0x21, 5) are refused and stalled
    // like any request but SET_ADDRESS (0x00, 5).
    const cases = [_]struct { request_type: u8, request: u8 }{
        .{ .request_type = 0x00, .request = 9 },
        .{ .request_type = 0x21, .request = 5 },
    };
    for (cases) |case| {
        var dev = Ep0Race.start();
        var ctl: testing.Ep0Recorder = .{};
        dev.refused = true;
        regs.BMREQUESTTYPE.raw = case.request_type;
        regs.BREQUEST.raw = case.request;
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        dev.poll(&ctl);
        try std.testing.expectEqual(null, ctl.last_request);
        try std.testing.expectEqual(ep0.Control.refused, dev.control);
        try std.testing.expectEqual(1, io.ep0_stall_writes);
        try std.testing.expect(!dev.refused);
    }
}

test "a refused request after SET_CONFIGURATION leaves configured() and the endpoint switch intact" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    var accepted: [2]u32 = undefined;
    for ([_]bool{ false, true }, &accepted) |taken_over, *enabled| {
        var dev = Ep0Race.start();
        var ctl: testing.ConfigurationController = .init;
        // Endpoints an earlier configuration left enabled.
        regs.EPINEN.raw = 0xff;
        regs.EPOUTEN.raw = 0xff;
        regs.BREQUEST.raw = @backingInt(usb.types.SetupRequest.set_configuration);
        regs.WVALUEL.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        // A control read latches after the status task of SET_CONFIGURATION.
        Ep0Race.arm(if (taken_over) .task_write else .none, .setup);
        dev.poll(&ctl);
        testing.on_register_access = null;
        try std.testing.expect(ctl.drivers() != null);
        try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(taken_over, dev.refused);
        try std.testing.expectEqual(@as(usize, @intFromBool(taken_over)), io.ep0_stall_writes);
        try std.testing.expect(regs.EPINEN.raw != 0xff);
        try std.testing.expect(regs.EPOUTEN.raw != 0xff);
        enabled.* = regs.EPINEN.raw << 8 | regs.EPOUTEN.raw;
    }
    try std.testing.expectEqual(accepted[0], accepted[1]);
}

test "reset, detach and enable clear a refusal" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer power_regs.* = .{};
    var ctl: testing.Ep0Recorder = .{};

    var dev = Ep0Race.start();
    dev.refused = true;
    regs.EVENTS_USBRESET.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expect(!dev.refused);

    dev = Ep0Race.start();
    dev.refused = true;
    power_regs.EVENTS_USBREMOVED.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(.detached, dev.power);
    try std.testing.expect(!dev.refused);

    dev = Ep0Race.start();
    dev.power = .enabling;
    dev.refused = true;
    regs.EVENTCAUSE.raw = CAUSE_READY;
    dev.poll(&ctl);
    try std.testing.expectEqual(.waiting_pwrrdy, dev.power);
    try std.testing.expect(!dev.refused);
}

test "init enables the cycle counter and ignores a failure to" {
    defer suspend_io.reset();
    suspend_io.reset();
    suspend_io.counter_available = false;
    _ = USBD.init();
    try std.testing.expect(!suspend_io.counter_enabled);
    suspend_io.counter_available = true;
    _ = USBD.init();
    try std.testing.expect(suspend_io.counter_enabled);
}

test "Nordic OUT session discard releases hardware packet without closing the listen" {
    const io = microzig.testing_io;
    const regs = peripherals.USBD;
    const n = 2;
    const bit = @as(u32, 1) << (16 + n);
    for ([_]bool{ false, true }) |reported_to_hal| {
        io.reset();
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
        _ = dev.out.listen(n);
        regs.SIZE.EPOUT[n].raw = 3;
        if (reported_to_hal) dev.out.arrived(n) else regs.EPDATASTATUS.raw = bit;

        dev.discard_pending_out(@fromBackingInt(n));
        try std.testing.expect(!dev.out.waiting[n]);
        try std.testing.expect(dev.out.listening[n]);
        try std.testing.expectEqual(0, regs.SIZE.EPOUT[n].raw);
    }
}

/// A controller that takes a control write's data stage packet by packet, as core does: it
/// reads each packet it is told of, then listens for the next one or accepts.
const Ep0Writer = struct {
    data: [130]u8 = undefined,
    len: usize = 0,
    packets: usize = 0,
    /// wLength of the request.
    total: usize = 0,

    pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
    pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
    pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime endpoint: usb.types.Endpoint) void {
        if (endpoint.num != .ep0 or endpoint.dir != .out) return;
        self.packets += 1;
        const n = itf.ep_readv(.ep0, &.{self.data[self.len..]});
        self.len += n;
        if (n == 64 and self.len < self.total)
            itf.ep_listen(.ep0, 64)
        else
            _ = itf.ep_writev(.ep0, &.{""});
    }
};

test "Nordic EP0 OUT capture with a clean post-copy check is delivered once" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const first: [64]u8 = @splat(0xa5);
    const second: [64]u8 = @splat(0x5a);
    const packets = [_][]const u8{ &first, &second, "\x01\x02" };
    for ([_]bool{ true, false }) |listened| {
        io.reset();
        io.dma_ready = true;
        var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .ep0_owned = true };
        var ctl: Ep0Writer = .{ .total = 130 };
        dev.control.setup(.{ .request_type = 0x21, .request = 0x09, .length = 130 });
        if (listened)
            USBD.ep_listen(&dev.interface, .ep0, 64)
        else
            try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{""}));
        for (packets, 0..) |packet, i| {
            // Each packet is let in by its own EP0RCVOUT; the last one gets the status stage.
            try std.testing.expectEqual(1, regs.TASKS_EP0RCVOUT.raw);
            regs.TASKS_EP0RCVOUT.raw = 0;
            regs.TASKS_STARTEPOUT[0].raw = 0;
            io.out_packet = packet;
            regs.SIZE.EPOUT[0].raw = @intCast(packet.len);
            regs.EVENTS_EP0DATADONE.raw = 1;
            dev.poll(&ctl);
            try std.testing.expectEqual(1, regs.TASKS_STARTEPOUT[0].raw);
            try std.testing.expectEqual(@intFromBool(i + 1 == packets.len), regs.TASKS_EP0STATUS.raw);
            if (i + 1 == packets.len) try std.testing.expectEqual(0, regs.TASKS_EP0RCVOUT.raw);
        }
        try std.testing.expect(!dev.dma.faulted);
        try std.testing.expectEqual(0, io.ep0_stall_writes);
        if (listened) {
            try std.testing.expectEqual(packets.len, ctl.packets);
            try std.testing.expectEqual(130, ctl.len);
            try std.testing.expectEqualSlices(u8, packets[0], ctl.data[0..64]);
            try std.testing.expectEqualSlices(u8, packets[1], ctl.data[64..128]);
            try std.testing.expectEqualSlices(u8, packets[2], ctl.data[128..130]);
        } else {
            // Accepted unseen: the controller is told of no packet.
            try std.testing.expectEqual(0, ctl.packets);
        }
        // Each packet is handed out once.
        var buf: [64]u8 = undefined;
        try std.testing.expectEqual(0, USBD.ep_readv(&dev.interface, .ep0, &.{&buf}));
    }
}

test "Nordic EP0 OUT capture whose post-copy check sees a replacement is retired without delivery, rearm or status" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    // The points of `e_outcap` in docs/design/usb-device.md, "EP0 stale-arm hardware tests":
    // after the SIZE.EPOUT[0] read and before STARTEPOUT[0] (pre), at the task write while
    // the copy runs (during), after ENDEPOUT[0] and before the post-copy check (post), and
    // after that check, while the USBD IRQ is restored (poll's second look).
    const Inject = struct {
        var at: testing.RegisterAccess = .dma_begin;
        var event: *@FieldType(@TypeOf(regs.*), "EVENTS_EP0SETUP") = &regs.EVENTS_EP0SETUP;
        fn hook(access: testing.RegisterAccess) void {
            if (access != at) return;
            // B is another control write, with different bytes on the way.
            regs.BMREQUESTTYPE.raw = 0x21;
            regs.BREQUEST.raw = 0x20;
            regs.WLENGTHL.raw = 7;
            event.raw = 1;
        }
    };
    const points = [_]testing.RegisterAccess{ .dma_begin, .ep0_task_write, .dma_end, .out_irq_restored };
    for (points) |point| {
        for ([_]bool{ true, false }) |reset| {
            for ([_]bool{ true, false }) |listened| {
                io.reset();
                io.dma_ready = true;
                io.irq_enabled = true;
                var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .ep0_owned = true };
                var ctl: Ep0Writer = .{ .total = 7 };
                dev.control.setup(.{ .request_type = 0x21, .request = 0x20, .length = 7 });
                if (listened)
                    USBD.ep_listen(&dev.interface, .ep0, 64)
                else
                    try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{""}));
                regs.TASKS_EP0RCVOUT.raw = 0;
                io.out_packet = "\x00\xc2\x01\x00\x00\x00\x08";
                regs.SIZE.EPOUT[0].raw = @intCast(io.out_packet.len);
                regs.EVENTS_EP0DATADONE.raw = 1;
                Inject.at = point;
                Inject.event = if (reset) &regs.EVENTS_USBRESET else &regs.EVENTS_EP0SETUP;
                {
                    testing.on_register_access = Inject.hook;
                    defer testing.on_register_access = null;
                    dev.poll(&ctl);
                }
                try std.testing.expectEqual(1, Inject.event.raw);
                try std.testing.expect(!dev.dma.faulted);
                // Not delivered, not rearmed, no status; the STALL the retirement asks for
                // meets the latched event at its guard and is not written either.
                try std.testing.expectEqual(0, ctl.packets);
                try std.testing.expectEqual(0, regs.TASKS_EP0RCVOUT.raw);
                try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
                try std.testing.expectEqual(0, io.ep0_stall_writes);
                // Retired: the request no longer owns EP0, and nothing it says is acted on.
                try std.testing.expect(!dev.ep0_owned);
                try std.testing.expect(dev.control.stalled);
                var buf: [64]u8 = undefined;
                try std.testing.expectEqual(0, USBD.ep_readv(&dev.interface, .ep0, &.{&buf}));
                USBD.ep_listen(&dev.interface, .ep0, 64);
                try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{""}));
                try std.testing.expectEqual(0, regs.TASKS_EP0RCVOUT.raw);
                try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
                if (reset) continue;

                // The next poll dispatches B, which does not inherit A's capture.
                var recorder: testing.Ep0Recorder = .{};
                dev.poll(&recorder);
                try std.testing.expectEqual(@as(?u8, 0x20), recorder.last_request);
                try std.testing.expect(dev.ep0_owned);
                try std.testing.expectEqual(0, USBD.ep_readv(&dev.interface, .ep0, &.{&buf}));
            }
        }
    }
}

test "Nordic EP0 current query follows ownership, replacement and reset" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    io.reset();
    var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected };
    // Nothing dispatched: EP0 is idle and refuses data and status arms.
    try std.testing.expect(!dev.interface.ep0_current());
    dev.control.setup(.{ .request_type = 0x80, .request = 6, .length = 18 });
    try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{"abc"}));
    try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[0].raw);
    try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{""}));
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    dev.control.setup(.{ .request_type = 0x21, .request = 0x20, .length = 7 });
    USBD.ep_listen(&dev.interface, .ep0, 64);
    try std.testing.expectEqual(0, regs.TASKS_EP0RCVOUT.raw);

    // A dispatched SETUP owns EP0 until a replacement or reset is visible.
    regs.BMREQUESTTYPE.raw = 0x80;
    regs.BREQUEST.raw = 6;
    regs.WLENGTHL.raw = 18;
    regs.EVENTS_EP0SETUP.raw = 1;
    const Probe = struct {
        current: ?bool = null,
        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
        pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {
            self.current = itf.ep0_current();
        }
        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
    };
    var probe: Probe = .{};
    dev.poll(&probe);
    try std.testing.expectEqual(@as(?bool, true), probe.current);
    // EP0 is not reconfigured under the request that owns it.
    USBD.ep_open(&dev.interface, &.{
        .endpoint = .out(.ep0),
        .attributes = .{ .transfer_type = .Control, .usage = .data },
        .max_packet_size = .from(8),
        .interval = 0,
    });
    try std.testing.expectEqual(MAX_PACKET_SIZE, dev.eps_out[0].max_packet_size);
    regs.EVENTS_EP0SETUP.raw = 1;
    try std.testing.expect(!dev.interface.ep0_current());
    regs.EVENTS_EP0SETUP.raw = 0;
    try std.testing.expect(dev.interface.ep0_current());
    regs.EVENTS_USBRESET.raw = 1;
    try std.testing.expect(!dev.interface.ep0_current());
    regs.EVENTS_USBRESET.raw = 0;
    dev.reset_endpoint_state();
    try std.testing.expect(!dev.interface.ep0_current());
}

test "Nordic refused SETUP does not own EP0" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    io.reset();
    var dev: USBD = .{ .interface = .{ .vtable = &USBD.vtable }, .power = .connected, .ep0_owned = true };
    var ctl: testing.Ep0Recorder = .{};
    dev.refused = true;
    regs.BMREQUESTTYPE.raw = 0x00;
    regs.BREQUEST.raw = 9;
    regs.EVENTS_EP0SETUP.raw = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(null, ctl.last_request);
    try std.testing.expect(!dev.interface.ep0_current());
    try std.testing.expectEqual(0, USBD.ep_writev(&dev.interface, .ep0, &.{""}));
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
}

// +++++++++++++++++++++++++++++++++++++++++++++++++
// CDC session retirement (docs/design/usb-device.md, "CDC ACM terminal sessions")
// +++++++++++++++++++++++++++++++++++++++++++++++++

const out_steps = [_]testing.RegisterAccess{
    .retire_out_entered, .retire_out_disabled, .retire_out_guarded, .retire_out_released, .retire_out_published,
};
const in_steps = [_]testing.RegisterAccess{
    .retire_in_entered, .retire_in_disarmed, .retire_in_guarded, .retire_in_cleared, .retire_in_published,
};

/// Watches one IN retirement (`USBD.retire_in`) through its hooks, the register fake's writes
/// and the cycle fake: the cycle at the disarm, at the W1C of the endpoint's EPDATASTATUS bit
/// and at its ENDEPIN clear (the write after the status read), the counter reads, EPINEN and
/// STALL writes made inside it, and a host ACK of the loaded packet on the first read at or
/// past `ack_after` cycles after the disarm. Only reads before the retirement publishes
/// count. Other steps go on to `testing.inject_on_access`.
const InGuardProbe = struct {
    var ep: u3 = 0;
    var ack_after: ?u32 = null;
    var retiring = false;
    var disarmed_at: ?u32 = null;
    var acked = false;
    var reads: usize = 0;
    var epinen_writes_at_entry: usize = 0;
    var epinen_writes: usize = 0;
    var epinen_kept = true;
    var stall_writes_at_entry: usize = 0;
    var stall_writes: usize = 0;
    /// Cycles from the disarm to the W1C of the endpoint's status bit, if one was written.
    var status_waited: ?u32 = null;
    /// Cycles from the disarm to the ENDEPIN clear, and the counter reads taken before it.
    var waited: ?u32 = null;
    var reads_at_end_clear: ?usize = null;
    var published = false;

    fn start(n: u3, ack_after_us: ?u32) void {
        ep = n;
        ack_after = if (ack_after_us) |us| us * 64 else null;
        retiring = false;
        disarmed_at = null;
        acked = false;
        reads = 0;
        epinen_writes_at_entry = 0;
        epinen_writes = 0;
        epinen_kept = true;
        stall_writes_at_entry = 0;
        stall_writes = 0;
        status_waited = null;
        waited = null;
        reads_at_end_clear = null;
        published = false;
        testing.on_register_access = on_access;
        suspend_io.on_cycle = on_cycle;
        microzig.testing_io.on_write = on_write;
    }

    fn stop() void {
        retiring = false;
        testing.stop_injecting();
        suspend_io.on_cycle = null;
        microzig.testing_io.on_write = null;
    }

    fn on_write(address: usize, value: u32) void {
        if (!retiring) return;
        const at = disarmed_at orelse return;
        const regs = peripherals.USBD;
        if (address == @intFromPtr(&regs.EPDATASTATUS) and value & (@as(u32, 1) << ep) != 0 and status_waited == null)
            status_waited = suspend_io.cycle -% at;
        if (address == @intFromPtr(&regs.EVENTS_ENDEPIN[ep]) and value == 0 and waited == null) {
            waited = suspend_io.cycle -% at;
            reads_at_end_clear = reads;
        }
    }

    fn ack() void {
        peripherals.USBD.EPDATASTATUS.raw |= @as(u32, 1) << ep;
        peripherals.USBD.EVENTS_EPDATA.raw = 1;
        microzig.testing_io.flip_toggle(0x80 | @as(u8, ep));
    }

    fn on_access(access: testing.RegisterAccess) void {
        const io = microzig.testing_io;
        switch (access) {
            .retire_in_entered => {
                retiring = true;
                epinen_writes_at_entry = io.epinen_writes;
                stall_writes_at_entry = io.stall_writes;
            },
            .retire_in_disarmed => disarmed_at = suspend_io.cycle,
            else => {},
        }
        if (retiring) {
            if (peripherals.USBD.EPINEN.raw & (@as(u32, 1) << ep) == 0) epinen_kept = false;
            epinen_writes = io.epinen_writes - epinen_writes_at_entry;
            stall_writes = io.stall_writes - stall_writes_at_entry;
        }
        if (access == .retire_in_published) {
            retiring = false;
            published = true;
        }
        testing.inject_on_access(access);
    }

    fn on_cycle() void {
        if (!retiring) return;
        reads += 1;
        const after = ack_after orelse return;
        const at = disarmed_at orelse return;
        if (!acked and suspend_io.cycle -% at >= after) {
            acked = true;
            ack();
        }
    }
};

test "Nordic DTR edge withdraws a loaded IN packet in place" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    suspend_io.reset();
    defer suspend_io.reset();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const n = b.in_num();
    io.dma_ready = true;
    try std.testing.expectEqual(5, serial.write("hello"));
    try std.testing.expect(serial.flush());
    try std.testing.expect(b.dev.in_busy[n]);
    const selector, const data = testing.disarm_words();
    selector.* = 0;
    data.* = 0;
    const toggle_writes = io.toggle_writes;
    const generation = serial.session().generation;

    b.line_state(true);
    try std.testing.expect(b.dev.interface.live());
    try std.testing.expectEqual(.connected, b.dev.power);
    try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
    // nrfx v4.7.1 usbd_ep_abort's disarm of the loaded packet.
    try std.testing.expectEqual(0x7B6 + 2 * (@as(u32, n) - 1), selector.*);
    try std.testing.expect(data.* & 2 != 0);
    try std.testing.expect(!b.dev.in_busy[n]);
    try std.testing.expect(regs.EPINEN.raw & (@as(u32, 1) << n) != 0);
    try std.testing.expectEqual(toggle_writes, io.toggle_writes);
    const session = serial.session();
    try std.testing.expectEqual(.open, session.phase);
    try std.testing.expectEqual(generation +% 1, session.generation);
    try std.testing.expect(session.tx_idle);
}

test "Nordic DTR edge retires deferred IN data and a deferred ZLP before the poll loads them" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    for ([_]usb.types.PacketLength{ 5, 0 }) |len| {
        suspend_io.reset();
        var b: testing.CDC_Bench = .{};
        const serial = try b.configure();
        const n = b.in_num();
        io.dma_ready = true;
        // A wake timeout left the packet in HAL RAM; the host's SETUP is what wakes the bus.
        serial.tx_ready.store(false, .seq_cst);
        b.dev.in_pending[n] = len;
        b.dev.in_busy[n] = true;

        b.line_state(true);
        try std.testing.expect(b.dev.interface.live());
        try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(null, b.dev.in_pending[n]);
        try std.testing.expect(!b.dev.in_busy[n]);
        try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[n].raw);
        try std.testing.expect(serial.session().tx_idle);
    }
}

test "Nordic IN retirement accounts a racing ACK once and reports no old completion" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.stop_injecting();
    for ([_]testing.RegisterAccess{ .retire_in_entered, .retire_in_disarmed, .retire_in_guarded }) |step| {
        suspend_io.reset();
        var b: testing.CDC_Bench = .{};
        const serial = try b.configure();
        const n = b.in_num();
        io.dma_ready = true;
        try std.testing.expectEqual(3, serial.write("old"));
        try std.testing.expect(serial.flush());
        const toggle_writes = io.toggle_writes;
        testing.inject = .in_ack;
        testing.inject_ep = n;
        testing.inject_at = &.{step};
        testing.on_register_access = testing.inject_on_access;

        b.line_state(true);
        try std.testing.expectEqual(1, testing.injections);
        testing.stop_injecting();
        try std.testing.expect(b.dev.interface.live());
        try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(0, regs.EPDATASTATUS.raw & (@as(u32, 1) << n));
        try std.testing.expectEqual(0, b.ctl.in_completions);
        // The host's ACK moved the toggle once, and the port did not write it.
        try std.testing.expectEqual(toggle_writes, io.toggle_writes);
        try std.testing.expectEqual(2, io.toggles[0x8 | @as(usize, n)]);

        // The next generation's packet is not completed by the old ACK.
        try std.testing.expectEqual(3, serial.write("new"));
        try std.testing.expect(serial.flush());
        b.dev.poll(&b.ctl);
        try std.testing.expect(b.dev.in_busy[n]);
        try std.testing.expect(!serial.tx_ready.load(.seq_cst));
    }
}

/// A loaded IN packet "old" with a host read pending, on the cycle fake at 1 us per read.
fn loaded_in_bench(b: *testing.CDC_Bench) !*usb.drivers.CDC.Runtime {
    suspend_io.reset();
    suspend_io.cycle_step = 64;
    const serial = try b.configure();
    microzig.testing_io.dma_ready = true;
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    try std.testing.expect(b.dev.in_busy[b.in_num()]);
    return serial;
}

test "Nordic IN retirement consumes an ACK that lands during its guard" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer InGuardProbe.stop();
    for ([_]u32{ 1, 45, 99 }) |us| {
        var b: testing.CDC_Bench = .{};
        const serial = try loaded_in_bench(&b);
        const n = b.in_num();
        const toggle_writes = io.toggle_writes;
        InGuardProbe.start(n, us);

        b.line_state(true);
        InGuardProbe.stop();
        // The ACK landed inside the retirement, which read on past it and cleared the status
        // bit only after the guard.
        try std.testing.expect(InGuardProbe.acked);
        try std.testing.expect((InGuardProbe.status_waited orelse 0) >= retire_guard_cycles);
        try std.testing.expect(InGuardProbe.published);
        try std.testing.expect(b.dev.interface.live());
        try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(0, regs.EPDATASTATUS.raw & (@as(u32, 1) << n));
        try std.testing.expect(!b.dev.in_busy[n]);
        try std.testing.expectEqual(0, b.ctl.in_completions);
        try std.testing.expectEqual(toggle_writes, io.toggle_writes);
        try std.testing.expectEqual(2, io.toggles[0x8 | @as(usize, n)]);
        try std.testing.expect(serial.session().tx_idle);
    }
}

test "Nordic stale IN ACK cannot complete the next session's first packet" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer InGuardProbe.stop();
    var b: testing.CDC_Bench = .{};
    const serial = try loaded_in_bench(&b);
    const n = b.in_num();
    InGuardProbe.start(n, 45);

    b.line_state(true);
    InGuardProbe.stop();
    // A retirement that returned before the ACK leaves it to land after B1's load.
    LateInAck.arm(n, !InGuardProbe.acked);
    try std.testing.expect(b.dev.interface.live());

    try std.testing.expectEqual(2, serial.write("B1"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqualSlices(u8, "B1", io.in_packet[0..io.in_len]);
    // The old ACK landed, in the retirement or after B1's load.
    try std.testing.expect(InGuardProbe.acked or LateInAck.fired);
    b.dev.poll(&b.ctl);
    // No completion until B1's own ACK, so the next write waits and B1 stays loaded.
    try std.testing.expectEqual(0, b.ctl.in_completions);
    try std.testing.expect(b.dev.in_busy[n]);
    try std.testing.expectEqual(2, serial.write("B2"));
    try std.testing.expect(!serial.flush());
    try std.testing.expectEqualSlices(u8, "B1", io.in_packet[0..io.in_len]);

    InGuardProbe.ack();
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(1, b.ctl.in_completions);
    try std.testing.expect(serial.flush());
    try std.testing.expectEqualSlices(u8, "B2", io.in_packet[0..io.in_len]);
    InGuardProbe.ack();
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(2, b.ctl.in_completions);
    try std.testing.expectEqual(0, regs.EPDATASTATUS.raw & (@as(u32, 1) << n));
}

test "Nordic IN retirement keeps EPINEN on" {
    defer suspend_io.reset();
    defer InGuardProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    InGuardProbe.start(b.in_num(), null);

    b.line_state(true);
    InGuardProbe.stop();
    try std.testing.expect(InGuardProbe.published);
    try std.testing.expectEqual(0, InGuardProbe.epinen_writes);
    try std.testing.expect(InGuardProbe.epinen_kept);
}

test "Nordic IN ACK after the guard stops the function" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const log_level = testing.quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    defer suspend_io.reset();
    defer InGuardProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    const n = b.in_num();
    const generation = b.dev.get_configuration_generation();
    regs.USBPULLUP.raw = 1;
    regs.ENABLE.raw = 1;
    regs.TASKS_STARTEPIN[n].raw = 0;
    InGuardProbe.start(n, null);
    testing.inject = .in_ack;
    testing.inject_ep = n;
    testing.inject_at = &.{.retire_in_cleared};

    b.line_state(true);
    const injections = testing.injections;
    InGuardProbe.stop();
    try std.testing.expectEqual(.detached, b.dev.interface.lifetime);
    try std.testing.expectEqual(1, injections);
    try std.testing.expectEqual(.detached, b.dev.power);
    try std.testing.expectEqual(0, regs.USBPULLUP.raw);
    try std.testing.expectEqual(0, regs.ENABLE.raw);
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(0, io.ep0_stall_writes);
    try std.testing.expectEqual(0, suspend_io.system_resets);
    try std.testing.expect(b.serial() == null);
    try std.testing.expect(b.dev.get_configuration_generation() != generation);
    try std.testing.expectEqual(0, b.ctl.in_completions);
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[n].raw);
}

test "Nordic reset during the IN guard leaves the ACK and the busy endpoint to the reset" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer InGuardProbe.stop();
    var b: testing.CDC_Bench = .{};
    const serial = try loaded_in_bench(&b);
    const n = b.in_num();
    const generation = b.dev.get_configuration_generation();
    // The host takes A during the guard, then resets the bus.
    InGuardProbe.start(n, 10);
    testing.inject = .usb_reset;
    testing.inject_at = &.{.retire_in_guarded};

    b.line_state(true);
    const injections = testing.injections;
    InGuardProbe.stop();
    try std.testing.expectEqual(.unavailable, b.dev.interface.lifetime);
    try std.testing.expectEqual(1, injections);
    try std.testing.expect(InGuardProbe.acked);
    try std.testing.expect(regs.EPDATASTATUS.raw & (@as(u32, 1) << n) != 0);
    try std.testing.expect(b.dev.in_busy[n]);
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(.fault, serial.session().phase);

    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, regs.EVENTS_USBRESET.raw);
    try std.testing.expect(b.serial() == null);
    try std.testing.expect(b.dev.interface.live());
    try std.testing.expect(b.dev.get_configuration_generation() != generation);
    try std.testing.expectEqual(0, b.ctl.in_completions);
}

test "Nordic halted IN retirement writes STALL again and still waits out the guard" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer InGuardProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    const n = b.in_num();
    const in: usb.types.Endpoint = .in(@fromBackingInt(n));
    try b.dev.interface.ep_halt(in);
    InGuardProbe.start(n, null);

    b.line_state(true);
    InGuardProbe.stop();
    try std.testing.expect(InGuardProbe.published);
    try std.testing.expectEqual(0, InGuardProbe.epinen_writes);
    try std.testing.expect(InGuardProbe.epinen_kept);
    try std.testing.expect(InGuardProbe.stall_writes >= 1);
    try std.testing.expectEqual(1, regs.HALTED.EPIN[n].raw);
    try std.testing.expect(b.dev.interface.halted.contains(in));
    // The guard came before the status read, which the ENDEPIN clear follows.
    try std.testing.expect((InGuardProbe.waited orelse 0) >= retire_guard_cycles);
}

test "Nordic IN guard on a stopped counter waits out its read bound" {
    defer suspend_io.reset();
    defer InGuardProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    suspend_io.counter_running = false;
    InGuardProbe.start(b.in_num(), null);

    b.line_state(true);
    InGuardProbe.stop();
    try std.testing.expect(InGuardProbe.published);
    try std.testing.expect(b.dev.interface.live());
    // The reads came before the status read, which the ENDEPIN clear follows.
    try std.testing.expect((InGuardProbe.reads_at_end_clear orelse 0) >= retire_guard_cycles);
}

/// The host ACKs the packet loaded on IN endpoint `n`: its status bit latches and its toggle
/// moves.
fn host_in_ack(n: u3) void {
    peripherals.USBD.EPDATASTATUS.raw |= @as(u32, 1) << n;
    peripherals.USBD.EVENTS_EPDATA.raw = 1;
    microzig.testing_io.flip_toggle(0x80 | @as(u8, n));
}

/// The host's packet `testing_io.out_packet` lands on OUT endpoint `n`: the slot fills, the
/// status bit latches and the toggle moves.
fn host_out_packet(n: u3) void {
    peripherals.USBD.SIZE.EPOUT[n].raw = @intCast(microzig.testing_io.out_packet.len);
    peripherals.USBD.EPDATASTATUS.raw |= @as(u32, 1) << (16 + @as(u5, n));
    peripherals.USBD.EVENTS_EPDATA.raw = 1;
    microzig.testing_io.flip_toggle(n);
}

/// SET_CONFIGURATION(`value`), dispatched by a poll.
fn select_configuration(b: *testing.CDC_Bench, value: u16) void {
    testing.CDC_Bench.setup(0x00, @backingInt(usb.types.SetupRequest.set_configuration), value, 0);
    b.dev.poll(&b.ctl);
    peripherals.USBD.TASKS_EP0STATUS.raw = 0;
}

/// Watches `USBD.ep_close_all` through its hooks, the register fake's writes and the cycle
/// fake: the cycle at `.close_all_disarmed` and at the EPDATASTATUS W1C after it, the counter
/// reads between the hooks and those taken before the W1C, EPINEN and EPOUTEN at the disarm,
/// and a late transaction on endpoint `ep` on the first read at or past `late_after` cycles
/// after the disarm. Only reads between `.close_all_disarmed` and `.close_all_cleared` count.
/// With `stop_counter` the counter stands still between them. Other steps go on to
/// `testing.inject_on_access`.
const CloseAllProbe = struct {
    const Late = enum { in_ack, out_packet };
    var ep: u3 = 0;
    var late: Late = .in_ack;
    var late_after: ?u32 = null;
    var stop_counter = false;
    var inside = false;
    var disarms: usize = 0;
    var clears: usize = 0;
    var disarmed_at: ?u32 = null;
    /// The cycle at the EPDATASTATUS W1C, the reads taken before it, and whether the late
    /// transaction had landed by then.
    var cleared_at: ?u32 = null;
    var reads_at_clear: ?usize = null;
    var injected_at_clear = false;
    var reads: usize = 0;
    var injected = false;
    var epinen_at_disarm: u32 = 0;
    var epouten_at_disarm: u32 = 0;

    fn start(n: u3, kind: Late, late_after_us: ?u32) void {
        ep = n;
        late = kind;
        late_after = if (late_after_us) |us| us * 64 else null;
        stop_counter = false;
        inside = false;
        disarms = 0;
        clears = 0;
        disarmed_at = null;
        cleared_at = null;
        reads_at_clear = null;
        injected_at_clear = false;
        reads = 0;
        injected = false;
        epinen_at_disarm = 0;
        epouten_at_disarm = 0;
        testing.on_register_access = on_access;
        suspend_io.on_cycle = on_cycle;
        microzig.testing_io.on_write = on_write;
    }

    fn stop() void {
        inside = false;
        testing.stop_injecting();
        suspend_io.on_cycle = null;
        microzig.testing_io.on_write = null;
    }

    /// The W1C of every data endpoint's status bit, after the disarm.
    fn on_write(address: usize, value: u32) void {
        if (!inside or address != @intFromPtr(&peripherals.USBD.EPDATASTATUS) or value != 0xFFFEFFFE) return;
        cleared_at = suspend_io.cycle;
        reads_at_clear = reads;
        injected_at_clear = injected;
    }

    /// Cycles from the disarm to the status W1C.
    fn waited() ?u32 {
        const at = disarmed_at orelse return null;
        return (cleared_at orelse return null) -% at;
    }

    fn on_access(access: testing.RegisterAccess) void {
        switch (access) {
            .close_all_disarmed => {
                inside = true;
                disarms += 1;
                disarmed_at = suspend_io.cycle;
                epinen_at_disarm = peripherals.USBD.EPINEN.raw;
                epouten_at_disarm = peripherals.USBD.EPOUTEN.raw;
                if (stop_counter) suspend_io.counter_running = false;
            },
            .close_all_cleared => {
                inside = false;
                clears += 1;
                if (stop_counter) suspend_io.counter_running = true;
            },
            else => {},
        }
        testing.inject_on_access(access);
    }

    fn on_cycle() void {
        if (!inside) return;
        reads += 1;
        const after = late_after orelse return;
        const at = disarmed_at orelse return;
        if (!injected and suspend_io.cycle -% at >= after) {
            injected = true;
            switch (late) {
                .in_ack => host_in_ack(ep),
                .out_packet => host_out_packet(ep),
            }
        }
    }
};

/// An ACK of the old packet that lands from the `on_dma_start` hook of the next IN load.
const LateInAck = struct {
    var ep: u3 = 0;
    var pending = false;
    var fired = false;

    fn arm(n: u3, armed: bool) void {
        ep = n;
        pending = armed;
        fired = false;
        suspend_io.on_dma_start = on_load;
    }

    fn on_load() void {
        if (!pending) return;
        pending = false;
        fired = true;
        host_in_ack(ep);
    }
};

/// Loads B1 on IN endpoint `n` of the new configuration and checks that only B1's own ACK
/// completes it, once.
fn expect_b1_completes_once(b: *testing.CDC_Bench, serial: *usb.drivers.CDC.Runtime, n: u3) !void {
    const io = microzig.testing_io;
    try std.testing.expect(b.dev.interface.live());
    try std.testing.expectEqual(2, serial.write("B1"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqualSlices(u8, "B1", io.in_packet[0..io.in_len]);
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, b.ctl.in_completions);
    try std.testing.expect(b.dev.in_busy[n]);

    host_in_ack(n);
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(1, b.ctl.in_completions);
    try std.testing.expect(!b.dev.in_busy[n]);
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(1, b.ctl.in_completions);
}

test "Nordic reconfiguration guard keeps a late IN ACK from completing the new first packet" {
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    for ([_]u32{ 1, 45, 99 }) |us| {
        var b: testing.CDC_Bench = .{};
        _ = try loaded_in_bench(&b);
        const n = b.in_num();
        CloseAllProbe.start(n, .in_ack, us);

        // SET_CONFIGURATION with the value already selected.
        const serial = try b.configure();
        CloseAllProbe.stop();
        // A reconfiguration that returned before the ACK leaves it to land after B1's load.
        LateInAck.arm(n, !CloseAllProbe.injected);
        try expect_b1_completes_once(&b, serial, n);
        try std.testing.expect(LateInAck.fired or CloseAllProbe.injected);
        // The ACK landed inside the guard, before the status W1C.
        try std.testing.expect(CloseAllProbe.injected);
        try std.testing.expect(CloseAllProbe.injected_at_clear);
        try std.testing.expectEqual(1, CloseAllProbe.disarms);
    }
}

test "Nordic IN ACK after the reconfiguration's clear is consumed by ep_open" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    const n = b.in_num();
    CloseAllProbe.start(n, .in_ack, null);
    testing.inject = .in_ack;
    testing.inject_ep = n;
    testing.inject_at = &.{.close_all_cleared};

    const serial = try b.configure();
    const injections = testing.injections;
    CloseAllProbe.stop();
    try std.testing.expectEqual(1, injections);
    try std.testing.expectEqual(0, regs.EPDATASTATUS.raw & (@as(u32, 1) << n));
    try expect_b1_completes_once(&b, serial, n);
}

test "Nordic reconfiguration guard keeps a late OUT packet from the new first listen" {
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    var b: testing.CDC_Bench = .{};
    suspend_io.reset();
    suspend_io.cycle_step = 64;
    _ = try b.configure();
    io.dma_ready = true;
    const n = b.out_num();
    try std.testing.expect(b.dev.out.listening[n]);
    io.out_packet = "old";
    CloseAllProbe.start(n, .out_packet, 45);

    const serial = try b.configure();
    CloseAllProbe.stop();
    const in_guard = CloseAllProbe.injected;
    // A reconfiguration that returned before the packet leaves it to land after `ep_open`.
    if (!in_guard) host_out_packet(n);
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, b.ctl.out_completions);
    try std.testing.expect(!serial.rx_ready.load(.seq_cst));

    io.out_packet = "new";
    host_out_packet(n);
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(1, b.ctl.out_completions);
    var buf: [64]u8 = undefined;
    // The first read fetches the packet from the port; the second returns it.
    try std.testing.expectEqual(0, serial.read(&buf));
    const len = serial.read(&buf);
    try std.testing.expectEqualSlices(u8, "new", buf[0..len]);
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(1, b.ctl.out_completions);
    // The packet landed inside the guard, before the status W1C.
    try std.testing.expect(in_guard);
    try std.testing.expect(CloseAllProbe.injected_at_clear);
}

test "Nordic reconfiguration waits one guard after disabling every data endpoint" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    const Reads = struct {
        var count: usize = 0;
        fn on_cycle() void {
            count += 1;
        }
        /// Opens every data endpoint in both directions and returns the counter reads taken.
        fn open_all(itf: *usb.DeviceInterface) usize {
            count = 0;
            suspend_io.on_cycle = on_cycle;
            defer suspend_io.on_cycle = null;
            for (1..NUM_EP) |i| {
                const num: usb.types.Endpoint.Num = @fromBackingInt(@as(u4, @intCast(i)));
                for ([_]usb.types.Endpoint{ .in(num), .out(num) }) |ep| {
                    const desc: usb.descriptor.Endpoint = .bulk(ep, 64);
                    itf.ep_open(&desc);
                }
            }
            return count;
        }
    };
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    try std.testing.expectEqual(0, Reads.open_all(&b.dev.interface));
    try std.testing.expectEqual(0xFF, regs.EPINEN.raw);
    try std.testing.expectEqual(0xFF, regs.EPOUTEN.raw);
    CloseAllProbe.start(0, .in_ack, null);

    _ = try b.configure();
    CloseAllProbe.stop();
    try std.testing.expectEqual(1, CloseAllProbe.disarms);
    try std.testing.expectEqual(1, CloseAllProbe.clears);
    // EP0 alone is enabled before the wait.
    try std.testing.expectEqual(1, CloseAllProbe.epinen_at_disarm);
    try std.testing.expectEqual(1, CloseAllProbe.epouten_at_disarm);
    // The wait comes between the disarm and the status W1C.
    const waited = CloseAllProbe.waited() orelse 0;
    try std.testing.expect(waited >= retire_guard_cycles);
    // One wait for all fourteen endpoints.
    try std.testing.expect(waited < 2 * retire_guard_cycles);
    // `ep_open` adds no wait.
    try std.testing.expectEqual(0, Reads.open_all(&b.dev.interface));
}

test "Nordic reconfiguration guard on a stopped counter waits out its read bound" {
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    CloseAllProbe.start(b.in_num(), .in_ack, null);
    CloseAllProbe.stop_counter = true;

    _ = try b.configure();
    CloseAllProbe.stop();
    try std.testing.expectEqual(1, CloseAllProbe.disarms);
    try std.testing.expectEqual(1, CloseAllProbe.clears);
    try std.testing.expect(suspend_io.counter_running);
    // The reads come before the status W1C.
    try std.testing.expect((CloseAllProbe.reads_at_clear orelse 0) >= retire_guard_cycles);
    try std.testing.expect(b.dev.interface.live());
}

test "Nordic deselect waits the reconfiguration guard before the next selection" {
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    const n = b.in_num();
    CloseAllProbe.start(n, .in_ack, 45);

    select_configuration(&b, 0);
    try std.testing.expect(b.serial() == null);
    const in_guard = CloseAllProbe.injected;
    // A deselect that returned before the ACK leaves it to land after it.
    if (!in_guard) host_in_ack(n);
    try std.testing.expectEqual(1, CloseAllProbe.disarms);
    // The ACK landed inside the guard, before the status W1C.
    try std.testing.expect(in_guard);
    try std.testing.expect(CloseAllProbe.injected_at_clear);
    try std.testing.expect((CloseAllProbe.waited() orelse 0) >= retire_guard_cycles);

    const serial = try b.configure();
    CloseAllProbe.stop();
    try std.testing.expectEqual(1, CloseAllProbe.disarms);
    try expect_b1_completes_once(&b, serial, n);
}

test "Nordic bus reset with a live configuration waits the reconfiguration guard" {
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    const n = b.in_num();
    CloseAllProbe.start(n, .in_ack, null);

    peripherals.USBD.EVENTS_USBRESET.raw = 1;
    b.dev.poll(&b.ctl);
    try std.testing.expect(b.serial() == null);
    // The old ACK lands after the reset branch's `ep_close_all`.
    host_in_ack(n);
    try std.testing.expectEqual(1, CloseAllProbe.disarms);
    try std.testing.expect((CloseAllProbe.waited() orelse 0) >= retire_guard_cycles);

    const serial = try b.configure();
    CloseAllProbe.stop();
    try std.testing.expectEqual(1, CloseAllProbe.disarms);
    try expect_b1_completes_once(&b, serial, n);
}

test "Nordic reconfiguration with inaccessible endpoints touches no register and reads no cycle" {
    defer suspend_io.reset();
    defer CloseAllProbe.stop();
    const Watch = struct {
        var vtable: usb.DeviceInterface.VTable = undefined;
        var calls: usize = 0;
        var registers_changed = false;
        var cycles_read: usize = 0;

        fn close(itf: *usb.DeviceInterface) void {
            calls += 1;
            const self: *USBD = @fieldParentPtr("interface", itf);
            const before = peripherals.USBD.*;
            const generation = self.configuration_generation;
            const reads = CloseAllProbe.reads;
            CloseAllProbe.inside = true;
            USBD.ep_close_all(itf);
            CloseAllProbe.inside = false;
            cycles_read = CloseAllProbe.reads - reads;
            registers_changed = !std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(peripherals.USBD)) or
                generation != self.configuration_generation;
        }
    };
    var b: testing.CDC_Bench = .{};
    _ = try loaded_in_bench(&b);
    Watch.vtable = b.dev.interface.vtable.*;
    Watch.vtable.ep_close_all = Watch.close;
    Watch.calls = 0;
    b.dev.interface.vtable = &Watch.vtable;
    CloseAllProbe.start(b.in_num(), .in_ack, null);

    // VBUS loss stops the function; core then drops the runtime through `ep_close_all`.
    power_regs.EVENTS_USBREMOVED.raw = 1;
    b.dev.poll(&b.ctl);
    CloseAllProbe.stop();
    try std.testing.expectEqual(.detached, b.dev.power);
    try std.testing.expect(b.serial() == null);
    try std.testing.expectEqual(1, Watch.calls);
    try std.testing.expect(!Watch.registers_changed);
    try std.testing.expectEqual(0, Watch.cycles_read);
    try std.testing.expectEqual(0, CloseAllProbe.disarms);
}

test "Nordic OUT retirement discards a late old packet at disable, status clear and slot release" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.stop_injecting();
    for ([_]testing.RegisterAccess{ .retire_out_disabled, .retire_out_guarded, .retire_out_released }) |step| {
        suspend_io.reset();
        var b: testing.CDC_Bench = .{};
        const serial = try b.configure();
        const n = b.out_num();
        io.dma_ready = true;
        // Old packet A is copied into the HAL and reported, and the slot is free again.
        io.out_packet = "AAAAA";
        regs.SIZE.EPOUT[n].raw = 5;
        regs.EPDATASTATUS.raw = @as(u32, 1) << (16 + @as(u5, n));
        regs.EVENTS_EPDATA.raw = 1;
        b.dev.poll(&b.ctl);
        try std.testing.expect(serial.rx_ready.load(.seq_cst));
        const toggle_writes = io.toggle_writes;
        // Old packet B lands late during the retirement.
        io.out_packet = "BBBBB";
        testing.inject = .late_out;
        testing.inject_ep = n;
        testing.inject_at = &.{step};
        testing.on_register_access = testing.inject_on_access;

        b.line_state(true);
        try std.testing.expectEqual(1, testing.injections);
        testing.stop_injecting();
        try std.testing.expect(b.dev.interface.live());
        try std.testing.expectEqual(.connected, b.dev.power);
        try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(0, regs.EPDATASTATUS.raw & (@as(u32, 1) << (16 + @as(u5, n))));
        try std.testing.expectEqual(0, regs.SIZE.EPOUT[n].raw);
        try std.testing.expect(regs.EPOUTEN.raw & (@as(u32, 1) << n) != 0);
        try std.testing.expectEqual(toggle_writes, io.toggle_writes);
        try std.testing.expectEqual(0, b.dev.out_len[n]);
        try std.testing.expect(!b.dev.out.waiting[n]);
        try std.testing.expect(b.dev.out.listening[n]);

        // Neither A nor B reaches the next generation.
        b.dev.poll(&b.ctl);
        try std.testing.expect(!serial.rx_ready.load(.seq_cst));
        var buf: [64]u8 = undefined;
        try std.testing.expectEqual(0, serial.read(&buf));
        try std.testing.expectEqual(.open, serial.session().phase);
    }
}

test "Nordic OUT retirement discards old packets in the HAL copy and in the hardware slot" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    suspend_io.reset();
    defer suspend_io.reset();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const n = b.out_num();
    const status = @as(u32, 1) << (16 + @as(u5, n));
    // The session opens first, so the edge under test is a fall.
    b.line_state(true);
    regs.TASKS_EP0STATUS.raw = 0;
    io.dma_ready = true;
    io.out_packet = "AAAAA";
    regs.SIZE.EPOUT[n].raw = 5;
    regs.EPDATASTATUS.raw = status;
    regs.EVENTS_EPDATA.raw = 1;
    b.dev.poll(&b.ctl);
    try std.testing.expect(serial.rx_ready.load(.seq_cst));
    // B is ACKed into the slot while A waits for the driver.
    regs.SIZE.EPOUT[n].raw = 5;
    regs.EPDATASTATUS.raw = status;
    regs.EVENTS_EPDATA.raw = 1;
    b.dev.poll(&b.ctl);
    try std.testing.expect(b.dev.out.waiting[n]);

    b.line_state(false);
    try std.testing.expect(b.dev.interface.live());
    try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(0, regs.SIZE.EPOUT[n].raw);
    try std.testing.expect(!b.dev.out.waiting[n]);
    try std.testing.expect(b.dev.out.listening[n]);
    try std.testing.expectEqual(0, b.dev.out_len[n]);
    b.dev.poll(&b.ctl);
    try std.testing.expect(!serial.rx_ready.load(.seq_cst));
}

test "Nordic OUT retirement stops the device on a toggle it cannot account for" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    const log_level = testing.quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    defer suspend_io.reset();
    defer testing.stop_injecting();
    const Case = struct { inject: testing.Injection, at: []const testing.RegisterAccess };
    for ([_]Case{
        // The toggle moved and no packet latched.
        .{ .inject = .out_toggle, .at = &.{.retire_out_disabled} },
        // Two packets landed through a disabled endpoint.
        .{ .inject = .late_out, .at = &.{ .retire_out_disabled, .retire_out_released } },
    }) |case| {
        suspend_io.reset();
        var b: testing.CDC_Bench = .{};
        _ = try b.configure();
        const generation = b.dev.get_configuration_generation();
        testing.inject = case.inject;
        testing.inject_ep = b.out_num();
        testing.inject_at = case.at;
        testing.on_register_access = testing.inject_on_access;
        regs.USBPULLUP.raw = 1;
        regs.ENABLE.raw = 1;

        b.line_state(true);
        testing.stop_injecting();
        try std.testing.expectEqual(.detached, b.dev.interface.lifetime);
        try std.testing.expectEqual(.detached, b.dev.power);
        try std.testing.expectEqual(0, regs.USBPULLUP.raw);
        try std.testing.expectEqual(0, regs.ENABLE.raw);
        try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(0, io.ep0_stall_writes);
        try std.testing.expectEqual(0, suspend_io.system_resets);
        try std.testing.expect(b.serial() == null);
        try std.testing.expect(b.dev.get_configuration_generation() != generation);

        // The detach hold, then a fresh attachment with a live interface.
        b.dev.poll(&b.ctl);
        io.rtc_ticks +%= DETACH_HOLD_TICKS;
        b.dev.poll(&b.ctl);
        try std.testing.expectEqual(.enabling, b.dev.power);
        regs.EVENTCAUSE.raw = CAUSE_READY;
        b.dev.poll(&b.ctl);
        try std.testing.expectEqual(.waiting_pwrrdy, b.dev.power);
        try std.testing.expect(b.dev.interface.live());
    }
}

test "Nordic retirement keeps an OUT and an IN halt and their next PID" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    suspend_io.reset();
    defer suspend_io.reset();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const out: usb.types.Endpoint = .out(@fromBackingInt(b.out_num()));
    const in: usb.types.Endpoint = .in(@fromBackingInt(b.in_num()));
    io.dma_ready = true;
    // An IN packet is loaded and an OUT packet completed when the class halts both.
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    regs.SIZE.EPOUT[b.out_num()].raw = 5;
    regs.EPDATASTATUS.raw = @as(u32, 1) << (16 + @as(u5, b.out_num()));
    try b.dev.interface.ep_halt(out);
    try b.dev.interface.ep_halt(in);
    io.flip_toggle(b.out_num());
    io.flip_toggle(0x80 | @as(u8, b.in_num()));
    const toggles = io.toggles;
    const toggle_writes = io.toggle_writes;

    b.line_state(true);
    try std.testing.expect(b.dev.interface.live());
    try std.testing.expectEqual(1, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(1, regs.HALTED.EPOUT[b.out_num()].raw);
    try std.testing.expectEqual(1, regs.HALTED.EPIN[b.in_num()].raw);
    try std.testing.expect(b.dev.interface.halted.contains(out));
    try std.testing.expect(b.dev.interface.halted.contains(in));
    try std.testing.expectEqual(toggle_writes, io.toggle_writes);
    try std.testing.expectEqual(toggles, io.toggles);
    try std.testing.expectEqual(0, regs.SIZE.EPOUT[b.out_num()].raw);
    try std.testing.expectEqual(0, regs.EPDATASTATUS.raw);
    try std.testing.expect(b.dev.out.listening[b.out_num()]);
    try std.testing.expect(!b.dev.in_busy[b.in_num()]);
    try std.testing.expect(serial.session().tx_idle);
}

test "Nordic OUT after retirement delivers two new packets once and in order" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    suspend_io.reset();
    defer suspend_io.reset();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const n = b.out_num();
    const status = @as(u32, 1) << (16 + @as(u5, n));
    io.dma_ready = true;
    // An old packet was reported and not read: the driver's listen is spent.
    io.out_packet = "stale";
    regs.SIZE.EPOUT[n].raw = 5;
    regs.EPDATASTATUS.raw = status;
    regs.EVENTS_EPDATA.raw = 1;
    b.dev.poll(&b.ctl);
    try std.testing.expect(serial.rx_ready.load(.seq_cst));
    b.line_state(true);
    try std.testing.expect(b.dev.interface.live());

    io.out_packet = "first";
    regs.SIZE.EPOUT[n].raw = 5;
    regs.EPDATASTATUS.raw = status;
    regs.EVENTS_EPDATA.raw = 1;
    b.dev.poll(&b.ctl);
    // The second is ACKed into the slot before the driver has read the first.
    regs.SIZE.EPOUT[n].raw = 6;
    regs.EPDATASTATUS.raw = status;
    regs.EVENTS_EPDATA.raw = 1;
    b.dev.poll(&b.ctl);
    try std.testing.expect(b.dev.out.waiting[n]);

    // "first" is in the HAL's copy; the slot's packet is copied when the driver listens.
    io.out_packet = "second";
    var got: [32]u8 = undefined;
    var len: usize = 0;
    for (0..8) |_| {
        len += serial.read(got[len..]);
        b.dev.poll(&b.ctl);
    }
    try std.testing.expectEqualSlices(u8, "firstsecond", got[0..len]);
    try std.testing.expect(!serial.rx_ready.load(.seq_cst));
}

test "Nordic reset at any retirement step leaves the poll without a reply or tail" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.stop_injecting();
    for (out_steps ++ in_steps) |step| {
        suspend_io.reset();
        var b: testing.CDC_Bench = .{};
        const serial = try b.configure();
        const generation = b.dev.get_configuration_generation();
        const out_n = b.out_num();
        const notifi_n: u3 = @intCast(@backingInt(serial.descriptor.ep_notifi.endpoint.num));
        io.dma_ready = true;
        // A completion and a deferred IN packet co-latched with the edge.
        regs.EPDATASTATUS.raw = @as(u32, 1) << (16 + @as(u5, out_n));
        regs.EVENTS_EPDATA.raw = 1;
        b.dev.in_pending[notifi_n] = 1;
        b.dev.in_busy[notifi_n] = true;
        testing.inject = .usb_reset;
        testing.inject_at = &.{step};
        testing.on_register_access = testing.inject_on_access;

        b.line_state(true);
        try std.testing.expectEqual(1, testing.injections);
        testing.stop_injecting();
        try std.testing.expectEqual(.unavailable, b.dev.interface.lifetime);
        try std.testing.expectEqual(1, regs.EVENTS_USBRESET.raw);
        try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
        try std.testing.expectEqual(0, io.ep0_stall_writes);
        try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[notifi_n].raw);
        try std.testing.expectEqual(1, regs.EVENTS_EPDATA.raw);
        try std.testing.expect(!b.dev.out.waiting[out_n]);
        try std.testing.expectEqual(.fault, serial.session().phase);

        // The next poll takes the reset first and retires the configuration with it.
        b.dev.poll(&b.ctl);
        try std.testing.expectEqual(0, regs.EVENTS_USBRESET.raw);
        try std.testing.expect(b.serial() == null);
        try std.testing.expect(b.dev.interface.live());
        try std.testing.expect(b.dev.get_configuration_generation() != generation);
        try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[notifi_n].raw);
        try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    }
}

test "Nordic CDC flush with a latched reset revokes the configuration and submits nothing" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    suspend_io.reset();
    defer suspend_io.reset();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const n = b.in_num();
    io.dma_ready = true;
    regs.EVENTS_USBRESET.raw = 1;
    try std.testing.expectEqual(1, serial.write("x"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(.unavailable, b.dev.interface.lifetime);
    try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[n].raw);
    try std.testing.expect(!b.dev.in_busy[n]);
    try std.testing.expectEqual(.connected, b.dev.power);

    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, regs.EVENTS_USBRESET.raw);
    try std.testing.expect(b.serial() == null);
    try std.testing.expect(b.dev.interface.live());
}

test "Nordic ZLP after a completion with a latched reset revokes and ends the completion walk" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    suspend_io.reset();
    defer suspend_io.reset();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const n = b.in_num();
    const out_n = b.out_num();
    io.dma_ready = true;
    const full: [64]u8 = @splat('z');
    try std.testing.expectEqual(64, serial.write(&full));
    try std.testing.expect(b.dev.in_busy[n]);
    regs.TASKS_STARTEPIN[n].raw = 0;
    // The host takes the full packet and an OUT completion latches with it.
    regs.EPDATASTATUS.raw = (@as(u32, 1) << n) | (@as(u32, 1) << (16 + @as(u5, out_n)));
    regs.EVENTS_EPDATA.raw = 1;
    b.ctl.reset_on_in = true;

    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(.unavailable, b.dev.interface.lifetime);
    try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[n].raw);
    try std.testing.expectEqual(64, regs.EPIN[n].MAXCNT.raw);
    try std.testing.expect(!b.dev.out.waiting[out_n]);
    try std.testing.expectEqual(1, regs.EVENTS_USBRESET.raw);

    b.ctl.reset_on_in = false;
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, regs.EVENTS_USBRESET.raw);
    try std.testing.expect(b.serial() == null);
    try std.testing.expect(b.dev.interface.live());
}

test "Nordic CDC submission that meets a reset after its reset check revokes without stopping" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    suspend_io.reset();
    defer suspend_io.reset();
    defer testing.stop_injecting();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const n = b.in_num();
    regs.USBPULLUP.raw = 1;
    regs.ENABLE.raw = 1;
    io.dma_ready = true;
    const Inject = struct {
        // The reset latches after `ep_writev` checked for one and disables the data
        // endpoints before EPINEN is read.
        fn reset(access: testing.RegisterAccess) void {
            if (access != .writev_reset_checked) return;
            testing.injections += 1;
            peripherals.USBD.EVENTS_USBRESET.raw = 1;
            peripherals.USBD.EPINEN.raw = 1;
        }
    };
    testing.on_register_access = Inject.reset;
    try std.testing.expectEqual(1, serial.write("x"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(1, testing.injections);
    testing.stop_injecting();
    try std.testing.expectEqual(.unavailable, b.dev.interface.lifetime);
    try std.testing.expectEqual(.connected, b.dev.power);
    try std.testing.expectEqual(1, regs.USBPULLUP.raw);
    try std.testing.expectEqual(0, regs.TASKS_STARTEPIN[n].raw);
    try std.testing.expectEqual(0, suspend_io.system_resets);

    // The next poll takes the reset and retires the configuration with it.
    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, regs.EVENTS_USBRESET.raw);
    try std.testing.expect(b.serial() == null);
    try std.testing.expect(b.dev.interface.live());
}

test "Nordic OUT retirement whose fault reads meet a reset returns Unavailable" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    defer testing.stop_injecting();
    suspend_io.reset();
    var b: testing.CDC_Bench = .{};
    const serial = try b.configure();
    const generation = b.dev.get_configuration_generation();
    regs.USBPULLUP.raw = 1;
    regs.ENABLE.raw = 1;
    // After the last check before the toggle is compared, the toggle moves with no
    // packet to show for it and a reset latches.
    testing.inject = .usb_reset_after_out_toggle;
    testing.inject_ep = b.out_num();
    testing.inject_at = &.{.retire_out_released};
    testing.on_register_access = testing.inject_on_access;

    b.line_state(true);
    try std.testing.expectEqual(1, testing.injections);
    testing.stop_injecting();
    try std.testing.expectEqual(.unavailable, b.dev.interface.lifetime);
    try std.testing.expectEqual(.connected, b.dev.power);
    try std.testing.expectEqual(1, regs.USBPULLUP.raw);
    try std.testing.expectEqual(0, regs.TASKS_EP0STATUS.raw);
    try std.testing.expectEqual(0, io.ep0_stall_writes);
    try std.testing.expectEqual(.fault, serial.session().phase);

    b.dev.poll(&b.ctl);
    try std.testing.expectEqual(0, regs.EVENTS_USBRESET.raw);
    try std.testing.expect(b.serial() == null);
    try std.testing.expect(b.dev.interface.live());
    try std.testing.expect(b.dev.get_configuration_generation() != generation);
}

test "Nordic live CDC submission fault stops the device" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer suspend_io.reset();
    const log_level = testing.quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    const Fault = enum { busy, disabled, missing_end, missing_zlp_end };
    for ([_]Fault{ .busy, .disabled, .missing_end, .missing_zlp_end }) |fault| {
        suspend_io.reset();
        var b: testing.CDC_Bench = .{};
        const serial = try b.configure();
        const n = b.in_num();
        regs.USBPULLUP.raw = 1;
        regs.ENABLE.raw = 1;
        io.dma_ready = true;
        switch (fault) {
            .busy => {
                try std.testing.expectEqual(1, serial.write("x"));
                try std.testing.expect(serial.flush());
                // An idle endpoint takes a whole packet; a busy one is a HAL fault.
                try std.testing.expectEqual(0, b.dev.interface.ep_writev(@fromBackingInt(n), &.{"y"}));
            },
            .disabled => {
                regs.EPINEN.raw &= ~(@as(u32, 1) << n);
                try std.testing.expectEqual(1, serial.write("x"));
                try std.testing.expect(serial.flush());
            },
            .missing_end => {
                io.dma_ready = false;
                try std.testing.expectEqual(1, serial.write("x"));
                try std.testing.expect(serial.flush());
            },
            .missing_zlp_end => {
                const full: [64]u8 = @splat('z');
                try std.testing.expectEqual(64, serial.write(&full));
                io.dma_ready = false;
                regs.EPDATASTATUS.raw = @as(u32, 1) << n;
                regs.EVENTS_EPDATA.raw = 1;
                b.dev.poll(&b.ctl);
            },
        }
        try std.testing.expectEqual(.detached, b.dev.interface.lifetime);
        switch (fault) {
            .busy, .disabled => {
                // Hardware is reachable: the function stops, and the next poll tells core.
                try std.testing.expectEqual(0, suspend_io.system_resets);
                try std.testing.expectEqual(.detached, b.dev.power);
                try std.testing.expectEqual(0, regs.USBPULLUP.raw);
                try std.testing.expectEqual(0, regs.ENABLE.raw);
                b.dev.poll(&b.ctl);
                try std.testing.expect(b.serial() == null);
            },
            .missing_end, .missing_zlp_end => {
                // EasyDMA may still own the buffer: only a system reset recovers.
                try std.testing.expectEqual(1, suspend_io.system_resets);
                try std.testing.expect(b.dev.dma.faulted);
            },
        }
    }
}

test "Nordic detach hold is at least 2 ms from disable completion at every sampling phase and clock tolerance" {
    const regs = peripherals.USBD;
    const io = microzig.testing_io;
    defer io.reset();
    // Real time in 1/64 of a nominal RTC period at 32768 Hz: 2 ms is 4194.304 of these. The RTC
    // counts `rate_percent` percent of the nominal rate, from nominal up to the fastest the hold
    // is sized for.
    const steps_per_tick = 64;
    const two_ms_milli_steps = 4_194_304;
    for ([_]u64{ 100, 100 + detach_hold_fast_percent }) |rate_percent| {
        for ([_]u64{ 1000, std.math.maxInt(u24) - 3 }) |start_tick| {
            for (0..steps_per_tick) |phase| {
                io.reset();
                var dev = USBD.init();
                var ctl: testing.Ep0Recorder = .{};
                regs.ENABLE.raw = 1; // still disabling
                const start = start_tick * steps_per_tick * 100 / rate_percent;
                const disabled_at = start + phase;
                var t = start;
                const enabled_at = while (t < disabled_at + 200 * steps_per_tick) : (t += 1) {
                    if (t == disabled_at) regs.ENABLE.raw = 0;
                    io.rtc_ticks = @truncate(t * rate_percent / (100 * steps_per_tick));
                    dev.poll(&ctl);
                    if (t >= disabled_at and regs.ENABLE.raw != 0) break t;
                } else return error.NeverEnabled;
                try std.testing.expect((enabled_at - disabled_at) * 1000 >= two_ms_milli_steps);
            }
        }
    }
}

test "Nordic poll discards a SETUP latched together with a bus reset" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    var dev = Ep0Race.start();
    var ctl: testing.Ep0Recorder = .{};
    regs.BMREQUESTTYPE.raw = 0;
    regs.BREQUEST.raw = 0x44;
    regs.WLENGTHL.raw = 0;
    regs.EVENTS_USBRESET.raw = 1;
    regs.EVENTS_EP0SETUP.raw = 1;
    for (0..4) |_| dev.poll(&ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(0, ctl.setups);
    try std.testing.expectEqual(0, regs.EVENTS_EP0SETUP.raw);
}

const reset_then_setup = struct {
    /// A SETUP the host sends once the reset branch has cleared the reset's SETUP latch.
    fn latch(access: testing.RegisterAccess) void {
        if (access != .usb_reset_cleared) return;
        const regs = peripherals.USBD;
        regs.BMREQUESTTYPE.raw = 0;
        regs.BREQUEST.raw = 0x44;
        regs.WLENGTHL.raw = 0;
        regs.EVENTS_EP0SETUP.raw = 1;
        testing.on_register_access = null;
    }
};

test "Nordic poll keeps a SETUP latched after it clears the reset's SETUP latch" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    var dev = Ep0Race.start();
    var ctl: testing.Ep0Recorder = .{};
    regs.EVENTS_USBRESET.raw = 1;
    testing.on_register_access = reset_then_setup.latch;
    dev.poll(&ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(0, ctl.setups);
    for (0..3) |_| dev.poll(&ctl);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(@as(?u8, 0x44), ctl.last_request);
}

test "Nordic poll discards a SETUP latched with a reset whatever USBADDR reads" {
    const regs = peripherals.USBD;
    defer suspend_io.reset();
    defer testing.on_register_access = null;
    var dev = Ep0Race.start();
    var ctl: testing.Ep0Recorder = .{};
    // No source orders USBADDR's reset clearing against EVENTS_USBRESET, so an address
    // still set does not date the SETUP after the reset.
    regs.USBADDR.raw = 5;
    regs.BMREQUESTTYPE.raw = 0x80;
    regs.BREQUEST.raw = 6;
    regs.WLENGTHL.raw = 18;
    regs.EVENTS_USBRESET.raw = 1;
    regs.EVENTS_EP0SETUP.raw = 1;
    for (0..4) |_| dev.poll(&ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(0, ctl.setups);
}
