//! Bench probe for issue #132: what the nRF52840 USBD does with an endpoint-0 stage task
//! (EP0STATUS, EP0RCVOUT, EP0STALL, STARTEPIN[0]) written near a new SETUP. Test-only: it is
//! the measuring instrument for docs/design/usb-device.md, "Nordic EP0 action racing a new
//! SETUP", and it is driven by scripts/usb/usbd_ep0_probe.py, whose docstring has the bench
//! procedure.
//!
//! The HAL's USBD driver enumerates the device as a CDC console and serves it. A vendor
//! request ENTER, seen in the registers before the driver is polled, switches the image to
//! raw mode: the driver is no longer polled, and this file answers every SETUP on
//! `peripherals.USBD` itself, so the driver never sees a probed request. Raw mode answers
//! GET_DESCRIPTOR(device) and GET_STATUS(device), the probe's vendor requests, and stalls
//! anything else (the host's kernel may send requests meanwhile). It returns to the driver
//! on the vendor request LEAVE, or on a bus reset, which it leaves pending for the driver.
//!
//! One measurement: ARM (case, sequence number) is answered with a status stage, the case
//! runs, the host sends the request under test ("B", vendor request B_REQ), then checks
//! recovery with GET_DESCRIPTOR(device) (case K4), then reads the device's record with
//! RESULT. The SA cases put a request A, which the device leaves unanswered and the host
//! abandons, between ARM and B.
//!
//! Facts are from the nRF52840 Product Specification v1.11 (PS); USBD is §6.35.

const std = @import("std");
const console = @import("cdc_console");
const microzig = @import("microzig");
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const cpu = microzig.cpu;
const USBD = nrf.usbd.USBD;
const clocks = nrf.clocks;
const uart = nrf.uart.num(0);
const regs = microzig.chip.peripherals.USBD;

pub const panic = microzig.panic;

pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .log_scope_levels = &.{
        .{ .scope = .usb_dev, .level = .warn },
        .{ .scope = .usb_ctrl, .level = .warn },
        .{ .scope = .usb_cdc, .level = .warn },
    },
    .logFn = nrf.uart.log,
});

comptime {
    _ = microzig.export_startup();
}

// The host script finds the device by this serial number and compares raw mode's device
// descriptor (`device_descriptor`) with the one the driver serves.
const vendor_id = 0x1209;
const product_id = 0x0001;
const serial = "ep0probe";

var usb_device: USBD = undefined;

var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .vendor = .{ .id = vendor_id, .str = "pid.codes" },
    .product = .{ .id = product_id, .str = "nRF5x EP0 probe" },
    .bcd_device = .v1_00,
    .serial = serial,
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Board CDC", .itf_data_str = "Board CDC Data" } },
)}) = .init;

/// The same values as the controller's own descriptor above: the string indices follow
/// `DeviceController`'s order (manufacturer, product, serial), and bcdUSB is the driver's
/// `max_supported_bcd_usb`. The host checks it against the driver's before entering raw mode.
const device_descriptor: usb.descriptor.Device = .{
    .bcd_usb = USBD.device_capabilities.max_supported_bcd_usb,
    .device_triple = .unspecified,
    .max_packet_size0 = USBD.device_capabilities.max_packet_size0,
    .vendor = .from(vendor_id),
    .product = .from(product_id),
    .bcd_device = .v1_00,
    .manufacturer_s = 1,
    .product_s = 2,
    .serial_s = 3,
    .num_configurations = 1,
};

// ------------------------------------------------------------------------------------------
// Protocol shared with scripts/usb/usbd_ep0_probe.py
// ------------------------------------------------------------------------------------------

const vendor_out: u8 = 0x40; // host-to-device, vendor, device recipient
const vendor_in: u8 = 0xC0; // device-to-host, vendor, device recipient

const Request = enum(u8) {
    /// OUT, no data. Seen before the driver is polled; switches to raw mode.
    enter = 0x14,
    /// OUT, no data. Answered, then the driver is polled again.
    leave = 0x13,
    /// IN, 8 bytes: `ping_reply`. Only raw mode answers it.
    ping = 0x12,
    /// OUT, no data. wValue = case, wIndex = sequence number.
    arm = 0x10,
    /// IN, up to 64 bytes: the `Record` of the last ARM.
    result = 0x11,
    /// The request under test: OUT no-data, IN 8 bytes or OUT 8 bytes as the case says.
    /// wValue = sequence number.
    b = 0x20,
    /// SA cases only: the request the device leaves unanswered until the host gives up on
    /// it. IN 8 bytes (SAin) or OUT no-data (SAstatus). wValue = sequence number.
    a = 0x21,
    _,
};

const ping_reply = "EP0PROBE".*;

/// The 8 bytes a stale or a control STARTEPIN[0] loads.
const marker = "EP0MARK!".*;

const Case = enum(u16) {
    /// K1, cancel point: EP0STATUS in a tight loop until EP0SETUP reads set. B: OUT no-data.
    k1 = 1,
    /// K2a, carry-over: one EP0STATUS with EP0 idle, long before B. B: OUT no-data.
    k2a = 2,
    /// K2b, carry-over: STARTEPIN[0] with `marker` and ENDEPIN[0], long before B. B: IN 8.
    k2b = 3,
    /// K3a: on B's EP0SETUP, EP0STATUS then EP0STALL. B: OUT no-data.
    k3a = 4,
    /// K3b: on B's EP0SETUP, STARTEPIN[0] with `marker`, EP0STALL before ENDEPIN[0]. B: IN 8.
    k3b = 5,
    /// K3c: on B's EP0SETUP, STARTEPIN[0] with `marker`, ENDEPIN[0], then EP0STALL. B: IN 8.
    k3c = 6,
    /// K3d: on B's EP0SETUP, EP0RCVOUT then EP0STALL. B: OUT 8.
    k3d = 7,
    /// Controls, one per host outcome, so that each outcome is shown reachable.
    /// C0a: B (OUT no-data) answered with EP0STATUS: the host sees success.
    c0a = 8,
    /// C0b: B (IN 8) answered with `marker` and a status stage: the host reads the marker.
    c0b = 9,
    /// C0c: B (OUT no-data) answered with EP0STALL: the host sees STALL.
    c0c = 10,
    /// C0d: B (OUT no-data) not answered: the host times out.
    c0d = 11,
    /// K1 sweep: as K1, but each turn spins after the write so that turns are 2, 5, 10, 20,
    /// 50 or 100 us apart. If a write applies to B only when it lands within W before
    /// EP0SETUP reads set, B completes in about min(1, W / period) of the repetitions.
    k1s2 = 12,
    k1s5 = 13,
    k1s10 = 14,
    k1s20 = 15,
    k1s50 = 16,
    k1s100 = 17,
    /// CF, the design's confirm sequence: each turn reads EP0SETUP and USBRESET (the guard),
    /// writes EP0STATUS, then polls EP0SETUP for `confirm_cycles` and writes EP0STALL at
    /// first sight; turns start 2, 5 or 10 us apart, or when the poll ends if that is later.
    /// No other answer for B. B: OUT no-data. The design holds if B never completes.
    cf2 = 18,
    cf5 = 19,
    cf10 = 20,
    /// D sweep: on B's EP0SETUP, EP0STATUS, then EP0STALL D later; D = 0.5 to 32 us. B: OUT
    /// no-data. D1000 is the control that shows a late enough STALL lets B complete.
    d0_5 = 21,
    d1 = 22,
    d2 = 23,
    d4 = 24,
    d8 = 25,
    d16 = 26,
    d32 = 27,
    d1000 = 28,
    /// DI sweep: on B's EP0SETUP, STARTEPIN[0] with `marker`, then EP0STALL D after
    /// ENDEPIN[0]; D = 0 to 32 us. B: IN 8. DI1000 is the control that shows a late enough
    /// STALL lets the data stage through (EP0DATADONE) before it fails the status stage.
    di0 = 29,
    di2 = 30,
    di8 = 31,
    di32 = 32,
    di1000 = 33,
    /// DMA: STARTEPIN[0] with `marker` back to back, each waited to ENDEPIN[0], until
    /// EP0SETUP reads set (polled during and after each EasyDMA). DMAa: no answer, except an
    /// EP0STATUS once EP0DATADONE shows the host took data, so the host can report it. DMAb:
    /// EP0STALL at first sight, during the EasyDMA if that is where it was seen. B: IN 8.
    dma_a = 34,
    dma_b = 35,
    /// SA: A arrives and is left unanswered; `stale_after_a_cycles` after it, when the host
    /// has given up on A and not yet sent B, the device writes the task chosen for A, then
    /// gives B no answer. SAin: A and B IN 8, the task STARTEPIN[0] with `marker` (and the
    /// EP0STATUS on EP0DATADONE as in DMAa). SAstatus: A and B OUT no-data, the task EP0STATUS.
    sa_in = 36,
    sa_status = 37,
    /// C0e: B (OUT 8) answered as a control write: EP0RCVOUT, EP0DATADONE, STARTEPOUT[0],
    /// ENDEPOUT[0], EP0STATUS (PS §6.35.9.2). The host sees success.
    c0e = 38,

    /// Turn period of a K1 sweep case, in microseconds; 0 for the tight loop.
    fn k1_period_us(case: Case) u32 {
        return switch (case) {
            .k1s2 => 2,
            .k1s5 => 5,
            .k1s10 => 10,
            .k1s20 => 20,
            .k1s50 => 50,
            .k1s100 => 100,
            else => 0,
        };
    }

    /// Turn period of a CF case, in microseconds.
    fn confirm_period_us(case: Case) u32 {
        return switch (case) {
            .cf2 => 2,
            .cf5 => 5,
            .cf10 => 10,
            else => 0,
        };
    }

    /// D of a D or DI case, in cycles.
    fn stall_delay_cycles(case: Case) u32 {
        return switch (case) {
            .d0_5 => cycles_per_us / 2,
            .d1 => 1 * cycles_per_us,
            .d2, .di2 => 2 * cycles_per_us,
            .d4 => 4 * cycles_per_us,
            .d8, .di8 => 8 * cycles_per_us,
            .d16 => 16 * cycles_per_us,
            .d32, .di32 => 32 * cycles_per_us,
            .d1000, .di1000 => 1000 * cycles_per_us,
            else => 0,
        };
    }
};

/// Why the case ended on the device.
const Outcome = enum(u8) {
    /// B's SETUP was seen and the case ran to the end of its observation window.
    b_seen = 0,
    /// No SETUP within `b_wait_cycles`.
    no_b = 1,
    /// A bus reset came first; it is left pending for the driver.
    reset = 2,
    /// A SETUP came during the settle time after ARM, before the case could start.
    early_setup = 3,
    /// SA: the first SETUP after ARM was not A (the host's kernel, most likely). It is left
    /// latched for the dispatcher.
    not_a = 4,
    /// Not run yet (RESULT before any ARM) or an unknown case.
    none = 0xFF,
};

const Flags = packed struct(u16) {
    /// EP0DATADONE latched during the settle time after ARM's status stage.
    datadone_at_settle: bool = false,
    /// EP0DATADONE was set when B's SETUP was seen (after the case's tasks for K3).
    datadone_at_b: bool = false,
    /// EP0DATADONE latched at some point in the observation window.
    datadone_after_b: bool = false,
    /// The observation window ended on a new SETUP (normally the host's K4 request).
    window_ended_by_setup: bool = false,
    /// The observation window ended on a bus reset.
    window_ended_by_reset: bool = false,
    /// CF, DMAb: EP0STALL was written on seeing EP0SETUP. D, DI: the delayed EP0STALL was
    /// written.
    stall_written: bool = false,
    /// CF: EP0SETUP was first seen by a turn's guard read, not by a confirm poll, so no
    /// EP0STALL was written.
    seen_at_guard: bool = false,
    /// DMA: EP0SETUP was first seen while an EasyDMA ran (before ENDEPIN[0]), not after it.
    setup_during_dma: bool = false,
    /// DMAb: the EP0STALL was written while the EasyDMA ran.
    stall_during_dma: bool = false,
    /// SA: a SETUP came before the stale task was due, so the task was not written.
    b_before_task: bool = false,
    /// D, DI: a newer SETUP (the host's K4) came during D, so the EP0STALL was not written.
    stall_skipped: bool = false,
    /// C0e: the 8 bytes EasyDMA copied out are `marker`, which the host sends.
    out_matched: bool = false,
    /// DMAa, SAin: EP0STATUS was written on EP0DATADONE after B.
    status_after_datadone: bool = false,
    _: u3 = 0,
};

/// What the device saw for one ARM, read back with RESULT. Little-endian, no padding; the
/// host unpacks it with `RECORD_FORMAT`.
const Record = extern struct {
    magic: u16 = 0x5045, // "EP" little-endian
    case: u16 = 0,
    seq: u16 = 0,
    outcome: Outcome = .none,
    reserved: u8 = 0,
    flags: Flags = .{},
    /// The SETUP registers when B was seen: bmRequestType, bRequest, wValue, wIndex, wLength.
    setup: [8]u8 = @splat(0),
    reserved2: u16 = 0,
    /// K1, CF: EP0STATUS writes in the loop; DMA: EasyDMA transfers started. And the DWT
    /// cycles from the loop's start to EP0SETUP being seen.
    k1_iterations: u32 = 0,
    k1_cycles: u32 = 0,
    /// K2, SA: cycles from the stale task to B's SETUP being seen.
    stale_to_b_cycles: u32 = 0,
    /// K3: cycles from B's SETUP being seen to the EP0STALL write. CF, DMAb: from the read
    /// that saw EP0SETUP to the end of the EP0STALL write.
    setup_to_stall_cycles: u32 = 0,
    /// K2b, K3b, K3c, C0b, DI, SAin: cycles from STARTEPIN[0] to ENDEPIN[0] (DMA: of the
    /// last transfer). C0e: STARTEPOUT[0] to ENDEPOUT[0].
    endepin_cycles: u32 = 0,
    /// Cycles from B's SETUP being seen to EP0DATADONE first seen, if `datadone_after_b`.
    datadone_cycles: u32 = 0,
    /// How long the observation window ran.
    window_cycles: u32 = 0,
    /// CF: cycles from the last EP0STATUS write to the read that saw EP0SETUP set. DMA: from
    /// the last STARTEPIN[0] to that read.
    seen_delay_cycles: u32 = 0,
    /// D, DI: cycles from the task (the EP0STATUS write; ENDEPIN[0] seen) to the end of the
    /// EP0STALL write.
    task_to_stall_cycles: u32 = 0,
    /// SA: cycles from A's SETUP being seen to the stale task.
    a_to_task_cycles: u32 = 0,
};

comptime {
    // The layout `RECORD_FORMAT` ("<HHHBBH8sH10I") unpacks.
    std.debug.assert(@offsetOf(Record, "flags") == 8);
    std.debug.assert(@offsetOf(Record, "setup") == 10);
    std.debug.assert(@offsetOf(Record, "k1_iterations") == 20);
    std.debug.assert(@offsetOf(Record, "seen_delay_cycles") == 48);
    std.debug.assert(@sizeOf(Record) == 60);
}

var record: Record = .{};

// ------------------------------------------------------------------------------------------
// Timing
// ------------------------------------------------------------------------------------------

/// "The CPU clock speed is 64 MHz" (PS §4.1.3.1); the DWT cycle counter counts it.
const cycles_per_ms: u32 = 64_000;
const cycles_per_us: u32 = 64;
const cycles = cpu.dwt_cycle_counter.read;

/// After ARM's status task, how long the case waits before it starts. The host waits longer
/// (`ARM_TO_B_S` in the script) before it sends B, so B comes after the case started.
const settle_cycles = 2 * cycles_per_ms;
/// The longest wait for B. The host sends B within milliseconds.
const b_wait_cycles = 2000 * cycles_per_ms;
/// How long EP0DATADONE is watched for after B. Shorter than the host's timeout for B.
const window_cycles = 20 * cycles_per_ms;
/// A bound on the wait for ENDEPIN[0] or EP0DATADONE of an answer, not a timing figure.
const answer_wait_cycles = 100 * cycles_per_ms;
/// The design's `ep0_confirm_cycles`: how long CF polls EP0SETUP after each write.
const confirm_cycles = 256;
/// SA: when the stale task is written, counted from A's SETUP being seen. The host gives up
/// on A after `A_TIMEOUT_MS` (50 ms) and sends B `A_TO_B_GAP_S` (30 ms) later, so this falls
/// about 15 ms after the host's timeout and before B; the script checks both margins.
const stale_after_a_cycles = 65 * cycles_per_ms;
/// D, DI: a D at least this long reads B's SETUP registers before the wait, since the
/// host's next SETUP can overwrite them during it; a shorter D reads them after the STALL,
/// so nothing comes between the task and the STALL but the wait.
const early_read_cycles = 64 * cycles_per_us;

// ------------------------------------------------------------------------------------------
// Registers
// ------------------------------------------------------------------------------------------

/// nRF52840 Revision 3 Errata, anomaly 199: write 0x00000082 to 0x40027C1C before an
/// EasyDMA transfer starts and 0 after it has ended. The address and values are those of
/// port/nordic/nrf5x/src/hal/usbd/errata.zig (`dma_begin`, `dma_end`), which cites nrfx
/// v3.9.0; that module is private to the HAL, so the probe writes the register itself.
const anomaly_199: *volatile microzig.mmio.Mmio(packed struct(u32) { value: u32 }) = @ptrFromInt(0x40027C1C);

fn dma_begin() void {
    anomaly_199.write_raw(0x00000082);
}

fn dma_end() void {
    anomaly_199.write_raw(0);
}

fn setup_pending() bool {
    return regs.EVENTS_EP0SETUP.raw != 0;
}

fn reset_pending() bool {
    return regs.EVENTS_USBRESET.raw != 0;
}

fn datadone() bool {
    return regs.EVENTS_EP0DATADONE.raw != 0;
}

/// The SETUP registers (PS §6.35.13.73 to .80), in wire order.
fn read_setup() [8]u8 {
    return .{
        @truncate(regs.BMREQUESTTYPE.raw),
        @truncate(regs.BREQUEST.raw),
        @truncate(regs.WVALUEL.raw),
        @truncate(regs.WVALUEH.raw),
        @truncate(regs.WINDEXL.raw),
        @truncate(regs.WINDEXH.raw),
        @truncate(regs.WLENGTHL.raw),
        @truncate(regs.WLENGTHH.raw),
    };
}

fn status() void {
    regs.TASKS_EP0STATUS.write_raw(1);
}

fn stall() void {
    regs.TASKS_EP0STALL.write_raw(1);
}

/// EasyDMA reads from RAM (PS §6.35.8), so every IN reply is copied here first.
var in_buf: [64]u8 align(4) = undefined;

/// C0e: where EasyDMA copies B's OUT data (PS §6.35.9.2).
var out_buf: [64]u8 align(4) = undefined;

/// Loads `in_buf[0..len]` and triggers STARTEPIN[0]: "For IN endpoints, a transaction over
/// USB gets automatically triggered when the EasyDMA transfer is complete" (PS §6.35.8).
/// Only one EasyDMA transfer may run at a time (PS §6.35.8); every caller waits for its
/// ENDEPIN[0] with `dma_in_wait` before anything else starts one.
fn dma_in_start(len: u32) void {
    regs.EPIN[0].PTR.write_raw(@intFromPtr(&in_buf));
    regs.EPIN[0].MAXCNT.write_raw(len);
    regs.EVENTS_ENDEPIN[0].write_raw(0);
    dma_begin();
    regs.TASKS_STARTEPIN[0].write_raw(1);
}

/// Waits for ENDEPIN[0] ("the entire buffer has been consumed", PS §6.35.8) and ends the
/// anomaly 199 workaround. A transfer that never ends leaves the workaround in place, as the
/// HAL does (usbd/dma.zig), and resets the chip: the host then sees the device go away.
fn dma_in_wait() u32 {
    const start = cycles();
    while (regs.EVENTS_ENDEPIN[0].raw == 0) {
        if (cycles() -% start >= answer_wait_cycles) {
            std.log.err("EP0 probe: ENDEPIN[0] never came; resetting", .{});
            board.reset();
        }
    }
    const took = cycles() -% start;
    regs.EVENTS_ENDEPIN[0].write_raw(0);
    dma_end();
    return took;
}

/// A whole control read reply: data stage of one packet, then the status stage after the
/// host has acknowledged it (EP0DATADONE, then EP0STATUS: PS §6.35.9.1, Figure 204). Gives
/// up if a SETUP or a reset comes first, leaving it for the dispatcher.
fn send_in(data: []const u8, w_length: u16) void {
    const len: u32 = @min(data.len, w_length, in_buf.len);
    @memcpy(in_buf[0..len], data[0..len]);
    regs.EVENTS_EP0DATADONE.write_raw(0);
    dma_in_start(len);
    _ = dma_in_wait();
    if (!wait_datadone()) return;
    regs.EVENTS_EP0DATADONE.write_raw(0);
    status();
}

// ------------------------------------------------------------------------------------------
// Cases
// ------------------------------------------------------------------------------------------

const Wait = enum { setup, reset, elapsed };

/// Waits up to `limit` cycles for a SETUP or a bus reset, leaving either latched.
inline fn wait_event(limit: u32) Wait {
    const start = cycles();
    while (true) {
        if (setup_pending()) return .setup;
        if (reset_pending()) return .reset;
        if (cycles() -% start >= limit) return .elapsed;
    }
}

/// B's SETUP has been seen: record its registers and clear the event, so the window can
/// tell the next SETUP. EP0DATADONE is left for the window.
fn take_b() void {
    record.setup = read_setup();
    regs.EVENTS_EP0SETUP.write_raw(0);
}

/// Watches EP0DATADONE after B for `window_cycles`, or until a new SETUP or a reset. Nothing
/// is cleared, so the dispatcher sees the SETUP or the reset that ended the window. With
/// `complete_in`, the first EP0DATADONE (the host took IN data that a stale STARTEPIN[0]
/// armed) is answered with EP0STATUS, so the host's call returns the bytes it read instead
/// of timing out on the status stage (PS §6.35.9.1, Figure 204).
fn observe(b_seen_at: u32, complete_in: bool) void {
    const start = cycles();
    while (true) {
        if (!record.flags.datadone_after_b and datadone()) {
            record.flags.datadone_after_b = true;
            record.datadone_cycles = cycles() -% b_seen_at;
            if (complete_in) {
                regs.EVENTS_EP0DATADONE.write_raw(0);
                status();
                record.flags.status_after_datadone = true;
            }
        }
        if (setup_pending()) {
            record.flags.window_ended_by_setup = true;
            break;
        }
        if (reset_pending()) {
            record.flags.window_ended_by_reset = true;
            break;
        }
        if (cycles() -% start >= window_cycles) break;
    }
    record.window_cycles = cycles() -% start;
    record.outcome = .b_seen;
}

/// Runs `case` after ARM's status task. Returns with any SETUP or reset that ended it still
/// latched.
fn run_case(case: Case) void {
    // Let ARM's status stage finish, then start from a clear EP0DATADONE.
    switch (wait_event(settle_cycles)) {
        .setup => {
            record.outcome = .early_setup;
            return;
        },
        .reset => {
            record.outcome = .reset;
            return;
        },
        .elapsed => {},
    }
    record.flags.datadone_at_settle = datadone();
    regs.EVENTS_EP0DATADONE.write_raw(0);

    // Interrupts are masked from here to the end of the window, so no handler stretches the
    // loops. The longest masked span is SA's: twice `b_wait_cycles`, `stale_after_a_cycles`
    // and `window_cycles`.
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    switch (case) {
        .k1, .k1s2, .k1s5, .k1s10, .k1s20, .k1s50, .k1s100 => run_k1(case.k1_period_us() * cycles_per_us),
        .k2a, .k2b => run_k2(case),
        .k3a, .k3b, .k3c, .k3d => run_k3(case),
        .c0a, .c0b, .c0c, .c0d, .c0e => run_control(case),
        .cf2, .cf5, .cf10 => run_confirm(case.confirm_period_us() * cycles_per_us),
        .d0_5, .d1, .d2, .d4, .d8, .d16, .d32, .d1000 => run_delay(false, case.stall_delay_cycles()),
        .di0, .di2, .di8, .di32, .di1000 => run_delay(true, case.stall_delay_cycles()),
        .dma_a, .dma_b => run_dma(case == .dma_b),
        .sa_in, .sa_status => run_stale_a(case == .sa_in),
    }
}

/// Waits for a SETUP (B's, in the cases that use it); false, with the outcome recorded, on a
/// bus reset or when none comes.
fn wait_b() bool {
    switch (wait_event(b_wait_cycles)) {
        .setup => return true,
        .reset => record.outcome = .reset,
        .elapsed => record.outcome = .no_b,
    }
    return false;
}

/// K1: EP0STATUS in a tight loop until EVENTS_EP0SETUP reads set; then no answer for B.
/// Each turn writes the task and then reads the event, so the last write either precedes
/// the SETUP or falls between its latch and the read that sees it; earlier writes span the
/// SETUP token and data packet. A B that completes was answered by one of these writes.
fn run_k1(period_cycles: u32) void {
    var iterations: u32 = 0;
    const start = cycles();
    while (true) {
        const written = cycles();
        regs.TASKS_EP0STATUS.write_raw(1);
        iterations += 1;
        while (cycles() -% written < period_cycles) {}
        if (regs.EVENTS_EP0SETUP.raw != 0) break;
        // The bounds are checked every 256 turns so the loop stays short.
        if (iterations & 0xFF == 0) {
            if (reset_pending()) {
                record.outcome = .reset;
                return;
            }
            if (cycles() -% start >= b_wait_cycles) {
                record.outcome = .no_b;
                return;
            }
        }
    }
    const seen = cycles();
    record.k1_iterations = iterations;
    record.k1_cycles = seen -% start;
    record.flags.datadone_at_b = datadone();
    take_b();
    observe(seen, false);
}

/// K2: one stale task with EP0 idle, long before B; then no answer for B.
fn run_k2(case: Case) void {
    const stale_at = cycles();
    switch (case) {
        .k2a => status(),
        .k2b => {
            @memcpy(in_buf[0..marker.len], &marker);
            dma_in_start(marker.len);
            record.endepin_cycles = dma_in_wait();
        },
        else => unreachable,
    }
    switch (wait_event(b_wait_cycles)) {
        .setup => {},
        .reset => {
            record.outcome = .reset;
            return;
        },
        .elapsed => {
            record.outcome = .no_b;
            return;
        },
    }
    const seen = cycles();
    record.stale_to_b_cycles = seen -% stale_at;
    record.flags.datadone_at_b = datadone();
    take_b();
    observe(seen, false);
}

/// K3: on reading EVENTS_EP0SETUP for B, task X and then EP0STALL; no other answer.
fn run_k3(case: Case) void {
    if (case == .k3b or case == .k3c) {
        // PTR and MAXCNT are written now so that STARTEPIN[0] follows the read directly.
        @memcpy(in_buf[0..marker.len], &marker);
        regs.EPIN[0].PTR.write_raw(@intFromPtr(&in_buf));
        regs.EPIN[0].MAXCNT.write_raw(marker.len);
        regs.EVENTS_ENDEPIN[0].write_raw(0);
    }
    const start = cycles();
    while (regs.EVENTS_EP0SETUP.raw == 0) {
        if (reset_pending()) {
            record.outcome = .reset;
            return;
        }
        if (cycles() -% start >= b_wait_cycles) {
            record.outcome = .no_b;
            return;
        }
    }
    const seen = cycles();
    switch (case) {
        .k3a => {
            regs.TASKS_EP0STATUS.write_raw(1);
            regs.TASKS_EP0STALL.write_raw(1);
            record.setup_to_stall_cycles = cycles() -% seen;
        },
        .k3b => {
            // STALL right after the start task, before ENDEPIN[0], as the design proposes.
            // The anomaly 199 workaround is active across it.
            dma_begin();
            regs.TASKS_STARTEPIN[0].write_raw(1);
            regs.TASKS_EP0STALL.write_raw(1);
            record.setup_to_stall_cycles = cycles() -% seen;
            record.endepin_cycles = dma_in_wait();
        },
        .k3c => {
            dma_begin();
            regs.TASKS_STARTEPIN[0].write_raw(1);
            record.endepin_cycles = dma_in_wait();
            regs.TASKS_EP0STALL.write_raw(1);
            record.setup_to_stall_cycles = cycles() -% seen;
        },
        .k3d => {
            regs.TASKS_EP0RCVOUT.write_raw(1);
            regs.TASKS_EP0STALL.write_raw(1);
            record.setup_to_stall_cycles = cycles() -% seen;
        },
        else => unreachable,
    }
    record.flags.datadone_at_b = datadone();
    take_b();
    observe(seen, false);
}

/// The controls: B answered correctly, stalled, or not answered.
fn run_control(case: Case) void {
    switch (wait_event(b_wait_cycles)) {
        .setup => {},
        .reset => {
            record.outcome = .reset;
            return;
        },
        .elapsed => {
            record.outcome = .no_b;
            return;
        },
    }
    const seen = cycles();
    record.flags.datadone_at_b = datadone();
    take_b();
    switch (case) {
        .c0a => status(),
        .c0b => {
            // A control read answered as `send_in` does: data stage, EP0DATADONE, then the
            // status task (PS §6.35.9.1, Figure 204).
            @memcpy(in_buf[0..marker.len], &marker);
            dma_in_start(marker.len);
            record.endepin_cycles = dma_in_wait();
            if (wait_datadone() and !setup_pending() and !reset_pending()) {
                record.flags.datadone_after_b = true;
                record.datadone_cycles = cycles() -% seen;
                status();
            }
        },
        .c0c => stall(),
        .c0d => {},
        .c0e => {
            // A control write as PS §6.35.9.2 (Figure 205) describes it: EasyDMA pointed at
            // the buffer, EP0RCVOUT lets the OUT+DATA be acknowledged, EP0DATADONE reports
            // it, STARTEPOUT[0] copies it to RAM, and EP0STATUS follows ENDEPOUT[0].
            regs.EPOUT[0].PTR.write_raw(@intFromPtr(&out_buf));
            regs.EPOUT[0].MAXCNT.write_raw(marker.len);
            regs.TASKS_EP0RCVOUT.write_raw(1);
            if (wait_datadone() and !setup_pending() and !reset_pending()) {
                record.flags.datadone_after_b = true;
                record.datadone_cycles = cycles() -% seen;
                regs.EVENTS_EP0DATADONE.write_raw(0);
                // SIZE.EPOUT[0] holds the received length; MAXCNT is not above it.
                const len: u32 = @min(regs.SIZE.EPOUT[0].raw, out_buf.len);
                regs.EPOUT[0].MAXCNT.write_raw(len);
                regs.EVENTS_ENDEPOUT[0].write_raw(0);
                dma_begin();
                const started = cycles();
                regs.TASKS_STARTEPOUT[0].write_raw(1);
                while (regs.EVENTS_ENDEPOUT[0].raw == 0) {
                    if (cycles() -% started >= answer_wait_cycles) {
                        std.log.err("EP0 probe: ENDEPOUT[0] never came; resetting", .{});
                        board.reset();
                    }
                }
                record.endepin_cycles = cycles() -% started;
                regs.EVENTS_ENDEPOUT[0].write_raw(0);
                dma_end();
                record.flags.out_matched = len == marker.len and std.mem.eql(u8, out_buf[0..marker.len], &marker);
                status();
            }
        },
        else => unreachable,
    }
    observe(seen, false);
}

/// CF: the design's guard, write and confirm, repeated until B's SETUP is seen. Each turn
/// reads EP0SETUP and USBRESET, writes EP0STATUS, and polls EP0SETUP for `confirm_cycles`;
/// at first sight it writes EP0STALL. Turns start `period_cycles` apart, or as soon as the
/// poll ends if that is later. A SETUP that a write captured and that first reads set later
/// than the poll is found by the next guard instead, with no STALL: if the host then sees
/// B complete, the design's confirm window is too short.
fn run_confirm(period_cycles: u32) void {
    var writes: u32 = 0;
    var written: u32 = 0;
    var seen: u32 = 0;
    const start = cycles();
    turns: while (true) {
        if (setup_pending()) {
            seen = cycles();
            record.flags.seen_at_guard = true;
            break;
        }
        if (reset_pending()) {
            record.outcome = .reset;
            return;
        }
        if (cycles() -% start >= b_wait_cycles) {
            record.outcome = .no_b;
            return;
        }
        written = cycles();
        status();
        writes += 1;
        while (cycles() -% written < confirm_cycles) {
            if (setup_pending()) {
                seen = cycles();
                stall();
                record.setup_to_stall_cycles = cycles() -% seen;
                record.flags.stall_written = true;
                break :turns;
            }
        }
        while (cycles() -% written < period_cycles) {}
    }
    record.k1_iterations = writes;
    record.k1_cycles = seen -% start;
    // Zero when the guard saw the SETUP before the first write.
    record.seen_delay_cycles = if (writes == 0) 0 else seen -% written;
    record.flags.datadone_at_b = datadone();
    take_b();
    observe(seen, false);
}

/// D, DI: on B's SETUP, EP0STATUS (D) or STARTEPIN[0] with `marker` waited to ENDEPIN[0]
/// (DI), then EP0STALL `delay` cycles after that point. A newer SETUP during the wait (the
/// host's K4, after B completed) cancels the STALL, so that request is not stalled.
fn run_delay(in: bool, delay: u32) void {
    if (in) {
        @memcpy(in_buf[0..marker.len], &marker);
        regs.EPIN[0].PTR.write_raw(@intFromPtr(&in_buf));
        regs.EPIN[0].MAXCNT.write_raw(marker.len);
        regs.EVENTS_ENDEPIN[0].write_raw(0);
    }
    if (!wait_b()) return;
    const seen = cycles();
    var task_at: u32 = undefined;
    if (in) {
        dma_begin();
        regs.TASKS_STARTEPIN[0].write_raw(1);
        record.endepin_cycles = dma_in_wait();
        task_at = cycles();
        regs.EVENTS_EP0SETUP.write_raw(0);
    } else {
        status();
        task_at = cycles();
        regs.EVENTS_EP0SETUP.write_raw(0);
    }
    if (delay >= early_read_cycles) record.setup = read_setup();
    const newer_setup = while (cycles() -% task_at < delay) {
        if (setup_pending()) break true;
    } else false;
    if (newer_setup) {
        record.flags.stall_skipped = true;
    } else {
        stall();
        record.task_to_stall_cycles = cycles() -% task_at;
        record.flags.stall_written = true;
    }
    if (delay < early_read_cycles) record.setup = read_setup();
    record.flags.datadone_at_b = datadone();
    observe(seen, false);
}

/// DMA: STARTEPIN[0] with `marker` back to back until EP0SETUP reads set, watching for it
/// during each EasyDMA and once after its ENDEPIN[0]. Each transfer runs inside the anomaly
/// 199 workaround and is waited to ENDEPIN[0] before the next (PS §6.35.8: one EasyDMA at a
/// time). With `stall_on_sight`, EP0STALL is written at the read that sees the SETUP, inside
/// the EasyDMA if that is where it was seen; otherwise B gets no answer (but see `observe`).
fn run_dma(stall_on_sight: bool) void {
    @memcpy(in_buf[0..marker.len], &marker);
    regs.EPIN[0].PTR.write_raw(@intFromPtr(&in_buf));
    regs.EPIN[0].MAXCNT.write_raw(marker.len);
    var transfers: u32 = 0;
    var started: u32 = 0;
    var seen: ?u32 = null;
    const start = cycles();
    while (seen == null) {
        regs.EVENTS_ENDEPIN[0].write_raw(0);
        dma_begin();
        started = cycles();
        regs.TASKS_STARTEPIN[0].write_raw(1);
        transfers += 1;
        while (regs.EVENTS_ENDEPIN[0].raw == 0) {
            if (seen == null and setup_pending()) {
                seen = see_setup(stall_on_sight);
                record.flags.setup_during_dma = true;
                record.flags.stall_during_dma = stall_on_sight;
            }
            if (cycles() -% started >= answer_wait_cycles) {
                std.log.err("EP0 probe: ENDEPIN[0] never came; resetting", .{});
                board.reset();
            }
        }
        record.endepin_cycles = cycles() -% started;
        regs.EVENTS_ENDEPIN[0].write_raw(0);
        dma_end();
        if (seen == null and setup_pending()) seen = see_setup(stall_on_sight);
        // The bounds are checked every 256 transfers so the transfers stay back to back.
        if (seen == null and transfers & 0xFF == 0) {
            if (reset_pending()) {
                record.outcome = .reset;
                return;
            }
            if (cycles() -% start >= b_wait_cycles) {
                record.outcome = .no_b;
                return;
            }
        }
    }
    record.k1_iterations = transfers;
    record.k1_cycles = seen.? -% start;
    record.seen_delay_cycles = seen.? -% started;
    record.flags.datadone_at_b = datadone();
    take_b();
    observe(seen.?, !stall_on_sight);
}

/// DMA: the read that saw EP0SETUP; writes EP0STALL at once with `stall_now`. Returns when
/// the SETUP was seen.
fn see_setup(stall_now: bool) u32 {
    const seen = cycles();
    if (stall_now) {
        stall();
        record.setup_to_stall_cycles = cycles() -% seen;
        record.flags.stall_written = true;
    }
    return seen;
}

/// SA: A is seen and left unanswered (the controller NAKs its next stage, PS §6.35.9). At
/// `stale_after_a_cycles` after it, after the host has given up on A, the task chosen for A
/// is written: STARTEPIN[0] with `marker`, waited to ENDEPIN[0] (`in`), or EP0STATUS. Then
/// B gets no answer (but see `observe`). A SETUP before the task is due is taken as B with
/// no task written, and flagged.
fn run_stale_a(in: bool) void {
    if (!wait_b()) return;
    const a_seen = cycles();
    const a = read_setup();
    if (a[1] != @backingInt(Request.a)) {
        // Left latched: the dispatcher answers it.
        record.setup = a;
        record.outcome = .not_a;
        return;
    }
    regs.EVENTS_EP0SETUP.write_raw(0);
    switch (wait_event(stale_after_a_cycles)) {
        .setup => {
            const seen = cycles();
            record.flags.b_before_task = true;
            record.flags.datadone_at_b = datadone();
            take_b();
            observe(seen, false);
            return;
        },
        .reset => {
            record.outcome = .reset;
            return;
        },
        .elapsed => {},
    }
    if (in) @memcpy(in_buf[0..marker.len], &marker);
    const task_at = cycles();
    record.a_to_task_cycles = task_at -% a_seen;
    if (in) {
        dma_in_start(marker.len);
        record.endepin_cycles = dma_in_wait();
    } else {
        status();
    }
    if (!wait_b()) return;
    const seen = cycles();
    record.stale_to_b_cycles = seen -% task_at;
    record.flags.datadone_at_b = datadone();
    take_b();
    observe(seen, in);
}

/// Waits a bounded time for EP0DATADONE; false if a SETUP or a reset comes first.
fn wait_datadone() bool {
    const start = cycles();
    while (!datadone()) {
        if (setup_pending() or reset_pending()) return false;
        if (cycles() -% start >= answer_wait_cycles) return false;
    }
    return true;
}

// ------------------------------------------------------------------------------------------
// Raw mode
// ------------------------------------------------------------------------------------------

/// Answers every SETUP until LEAVE or a bus reset. The driver is not polled meanwhile.
fn raw_mode() void {
    std.log.info("EP0 probe: raw mode", .{});
    defer std.log.info("EP0 probe: back to the driver", .{});
    while (true) {
        board.feed_bootloader_fallback();
        // Left latched: the driver's reset path reinitializes the controller.
        if (reset_pending()) return;
        if (!setup_pending()) continue;

        const setup = read_setup();
        regs.EVENTS_EP0SETUP.write_raw(0);
        regs.EVENTS_EP0DATADONE.write_raw(0);
        const request_type = setup[0];
        const value = std.mem.readInt(u16, setup[2..4], .little);
        const index = std.mem.readInt(u16, setup[4..6], .little);
        const length = std.mem.readInt(u16, setup[6..8], .little);

        if (request_type == vendor_out or request_type == vendor_in) {
            const request: Request = @fromBackingInt(@intCast(setup[1]));
            switch (request) {
                .enter => if (request_type == vendor_out and length == 0) status() else stall(),
                .leave => if (request_type == vendor_out and length == 0) {
                    status();
                    leave();
                    return;
                } else stall(),
                .ping => if (request_type == vendor_in) send_in(&ping_reply, length) else stall(),
                .result => if (request_type == vendor_in) send_in(std.mem.asBytes(&record), length) else stall(),
                .arm => if (request_type == vendor_out and length == 0) arm(value, index) else stall(),
                else => stall(),
            }
            continue;
        }
        // Standard requests to the device (USB 2.0 §9.4). SET_ADDRESS is handled by the
        // controller, and software must not start its status stage (PS §6.35.9, Note).
        switch (request_type) {
            0x80 => switch (setup[1]) {
                // GET_STATUS(device): bus powered, no remote wakeup enabled.
                0x00 => send_in(&[2]u8{ 0, 0 }, length),
                // GET_DESCRIPTOR(device); any other descriptor is stalled.
                0x06 => if (value == 0x0100) send_in(std.mem.asBytes(&device_descriptor), length) else stall(),
                else => stall(),
            },
            0x00 => if (setup[1] != 0x05) stall(),
            else => stall(),
        }
    }
}

fn arm(value: u16, seq: u16) void {
    const case = std.enums.fromInt(Case, value) orelse {
        stall();
        return;
    };
    record = .{ .case = value, .seq = seq };
    status();
    run_case(case);
}

/// LEAVE's status stage completes, then its EP0DATADONE (if any) is cleared, so the
/// driver's poll does not take it for a stage of the transfer it answered last.
fn leave() void {
    if (wait_event(settle_cycles) == .elapsed) regs.EVENTS_EP0DATADONE.write_raw(0);
}

// ------------------------------------------------------------------------------------------
// Main
// ------------------------------------------------------------------------------------------

pub fn init() void {
    _ = board.arm_bootloader_fallback(20_000);
    nrf.init();
}

pub fn main() !void {
    board.init();
    uart.apply(.{ .tx_pin = board.uart_tx, .rx_pin = board.uart_rx });
    nrf.uart.init_logger(uart);

    cpu.dwt_cycle_counter.enable() catch @panic("the DWT cycle counter is unavailable");
    clocks.hfxo.start();
    usb_device = .init();

    var lines: console.Lines = .{};
    var rx_buf: [64]u8 = undefined;
    while (true) {
        console.poll(&usb_device, &usb_controller);
        lines.sync_configuration(usb_device.get_configuration_generation());
        const cdc = console.serial(&usb_device, &usb_controller) orelse {
            lines.clear();
            continue;
        };
        board.feed_bootloader_fallback();
        const n = cdc.read(&rx_buf);
        for (rx_buf[0..n]) |byte| {
            const line = lines.push(byte) orelse continue;
            const command = std.mem.trim(u8, line, " ");
            if (std.mem.eql(u8, command, "uf2")) board.reboot_to_bootloader();
            // From here the driver is not polled, so every later SETUP, the host's ENTER
            // first, reaches raw mode. Catching ENTER as a vendor SETUP before each poll lost
            // the race to the driver whenever the SETUP latched after that check.
            if (std.mem.eql(u8, command, "raw")) {
                raw_mode();
                lines.clear();
                break;
            }
        }
    }
}
