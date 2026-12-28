//! WCH CH32V203 USBD (PMA-based USB device) backend
//!
//! This driver targets the USBD peripheral at 0x40005C00, which is a
//! PMA-based full-speed USB device controller similar to the STM32F103.
//! It uses EPR registers with toggle-on-write semantics and a Packet Memory
//! Area (PMA) at 0x40006000 for buffer storage.
//!
//! This is NOT the same as the USBFS/OTG peripheral at 0x50000000
//! (which uses DMA buffers in SRAM).
//! NOTE: Some variants of the ch32v203 have USBD, some have USBFS, and some
//! have both.
//!
//! Startup must establish usable HAL time before USB init.

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.usb_dev);

const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const usb = microzig.core.usb;
const types = usb.types;
const descriptor = usb.descriptor;
const usb_detach = @import("usb_detach.zig");
const is_test = @import("builtin").is_test;
const time = if (is_test) struct {
    fn is_usable() bool {
        return true;
    }
    fn delay_us_admitted(_: u32) void {
        // A detach interval: what the test places while the pull-up is off.
        if (!test_usb.attached) if (test_usb.during_detach) |action| {
            test_usb.during_detach = null;
            action();
        };
    }
} else @import("time.zig");
const clocks = if (is_test) struct {
    fn enable_usbd_clock() error{}!void {}
    fn note_claim() void {}
} else @import("clocks.zig");
const resources = @import("can_resources.zig");

pub const max_packet_size: u11 = 64;

pub const USB_MAX_ENDPOINTS_COUNT = 8;

const gpio = @import("gpio.zig");

/// Physical-layer USB setup: which pins to use for D-/D+.
/// Boards export a `usb_setup` const of this type.
pub const Setup = struct {
    /// USB D- pin (default PA11 for CH32V203).
    dm_pin: gpio.Pin = gpio.Pin.init(0, 11),
    /// USB D+ pin (default PA12 for CH32V203).
    dp_pin: gpio.Pin = gpio.Pin.init(0, 12),
};

pub const Config = struct {
    max_endpoints_count: comptime_int = USB_MAX_ENDPOINTS_COUNT,
    prefer_high_speed: bool = false,
    /// Unused for USBD (buffers live in PMA), kept for API compat.
    buffer_bytes: comptime_int = 0,
    /// Whether `ep_retire` retires a CDC session in place where it can, instead of
    /// stopping the function at every call. Defaults to `in_place_retirement`.
    retire_in_place: bool = in_place_retirement,
};

/// Whether USBD's in-place session retirement is selected by default. Hardware tests
/// H21 and H22 pass on this controller ("WCH retirement without a fence" in
/// docs/design/usb-device.md).
pub const in_place_retirement = true;

// --- Hardware peripheral access ---

/// USB peripheral (named "USBD" on CH32V103, "USB" on CH32V20x)
const USB_PERIPH = if (is_test) &test_usb else if (@hasDecl(peripherals, "USBD")) peripherals.USBD else peripherals.USB;

/// Base address derived from the peripheral pointer (used for EPR indexed access)
const USBD_BASE: usize = @intFromPtr(USB_PERIPH);

const extend = @import("extend.zig");

/// ISTR packed struct type (field names vary between chips: RST vs RESET)
const Istr = @TypeOf(USB_PERIPH.ISTR).underlying_type;

// ISTR bit masks for rc_w0 clearing (write 0 to clear, write 1 to keep).
// Raw masks are used because field names differ between chip variants.
const ISTR_ESOF: u16 = 1 << 8;
const ISTR_SOF: u16 = 1 << 9;
const ISTR_RST: u16 = 1 << 10;
const ISTR_SUSP: u16 = 1 << 11;
const ISTR_WKUP: u16 = 1 << 12;
const ISTR_ERR: u16 = 1 << 13;
const ISTR_PMAOVR: u16 = 1 << 14;

const EP_Type = enum(u2) { bulk = 0, control = 1, iso = 2, interrupt = 3 };
const Stat = enum(u2) { disabled = 0b00, stall = 0b01, nak = 0b10, valid = 0b11 };

/// Interrupts masked around a sequence of EPR accesses. Test builds count the depth in
/// the register model instead.
const Masked = if (is_test) struct {
    fn enter() @This() {
        test_usb.cs_depth += 1;
        return .{};
    }
    fn leave(_: @This()) void {
        test_usb.cs_depth -= 1;
        // A request raised while masked is taken at the unmask, as the PFIC takes it.
        if (test_usb.cs_depth == 0) {
            test_usb.on_unmask();
            irq_share.testing.run_pending();
        }
    }
} else struct {
    cs: microzig.interrupt.CriticalSection,
    fn enter() @This() {
        return .{ .cs = microzig.interrupt.enter_critical_section() };
    }
    fn leave(self: @This()) void {
        self.cs.leave();
    }
};

const irq_share = @import("irq_share.zig");

/// The EP0 gate ("WCH PMA SETUP slot against a merged data stage" in
/// docs/design/usb-device.md): `gated` types EP0 BULK while one of its CTR_RX latches is
/// held, so that the SIE NAKs a data OUT instead of merging it into the slot (hypothesis
/// G1 there; RM v2.5 §21.3.6, EPTYPE). No write lifts it under a hold: every hold stays
/// gated until its release (**Release before an IN** there).
const Gate = enum { open, gated };

/// The gate state the service on vector 36 and the poll share. The port changes it only
/// with interrupts masked, in the same section as the EPR0 or CNTR write it describes.
var gate: struct {
    ep0: Gate = .open,
    /// CNTR's CTRM as the port last wrote it: the software copy every CNTR write goes
    /// through.
    ctrm: bool = false,
    /// EPR0 and COUNT0_RX as read before the gate write (`ep0_latch` in the design):
    /// COUNT0_RX is never read after it, since a NAKed OUT can rewrite it (G1).
    latch_epr: u16 = 0,
    latch_count: u16 = 0,
    /// Latches the service cleared in the register and recorded here, one bit per
    /// endpoint (rule 6). A listened EP0 CTR_RX is never moved: it is the hold. Bit 0 of
    /// `rx_pending` is the record of a moved unlistened EP0 OUT ("EP0 OUT latches that no
    /// stage follows" in docs/design/usb-device.md).
    rx_pending: u32 = 0,
    tx_pending: u32 = 0,
    /// The record's latch may have taken a SETUP with it: the move's clear left SETUP set
    /// with CTR_RX clear, or COUNT0_RX was not 0 (a SETUP's bytes written over the held
    /// latch, G6). Set only by a move or the poll's late release, cleared only with the
    /// record.
    moved_lost_setup: bool = false,
    /// `ep0_expect_data`: the current request has a control-write data listen, recorded
    /// under a hold or published, whose packet the intake has not yet taken. An EP0 CTR_RX
    /// latch is listened when its SETUP bit or this is set. Written only masked.
    expect_data: bool = false,
    /// Gates the poll wrote because the service had not run for the latch (rule 3), and
    /// the poll's late moves of an unlistened latch.
    late_gates: u32 = 0,
    /// The EPRs the service visits: the running instance's endpoint count.
    endpoints: u4 = 1,
} = .{};

/// EP0's software fields in the gate constants of rule 2: CTR_RX and CTR_TX as 1, toggles
/// as 0, EA 0, EP_KIND 0, and EP_TYPE BULK (0) or CONTROL.
const epr0_gate: u16 = 0x8080;
const epr0_gate_move_tx: u16 = 0x8000;
const epr0_control_move_tx: u16 = 0x8200;
const epr0_control: u16 = @as(u16, @backingInt(EP_Type.control)) << 9;
/// The move of an unlistened EP0 OUT: CTR_RX written 0 (cleared), CTR_TX kept, EP_TYPE
/// CONTROL; and the same with a CTR_TX latched with it cleared too.
const epr0_move: u16 = 0x0280;
const epr0_move_tx: u16 = 0x0200;

/// The gates the poll wrote because the service had not run for the latch (rule 3), with
/// the poll's late moves of an unlistened latch, since the image started: a test or probe
/// build reads it to see whether the service runs on vector 36 ("Merged-stage gate installation" in docs/design/usb-device.md; H17 records
/// it). A fresh start after a detach keeps the count.
pub fn late_gate_count() u32 {
    return @atomicLoad(u32, &gate.late_gates, .monotonic);
}

const PendingDir = enum { rx, tx };

fn pending_set(dir: PendingDir) *u32 {
    return switch (dir) {
        .rx => &gate.rx_pending,
        .tx => &gate.tx_pending,
    };
}

fn pending_has(dir: PendingDir, ep: u4) bool {
    return @atomicLoad(u32, pending_set(dir), .seq_cst) & (@as(u32, 1) << ep) != 0;
}

fn pending_add(dir: PendingDir, ep: u4) void {
    _ = @atomicRmw(u32, pending_set(dir), .Or, @as(u32, 1) << ep, .seq_cst);
}

fn pending_clear(dir: PendingDir, ep: u4) void {
    _ = @atomicRmw(u32, pending_set(dir), .And, ~(@as(u32, 1) << ep), .seq_cst);
}

fn pending_any() u32 {
    return @atomicLoad(u32, &gate.rx_pending, .seq_cst) | @atomicLoad(u32, &gate.tx_pending, .seq_cst);
}

/// Writes CNTR from its software copy, with the function running and only the transfer
/// interrupt enabled while the gate is open (rule 9). Called masked.
fn write_cntr() void {
    USB_PERIPH.CNTR.write(.{ .FRES = 0, .PDWN = 0, .CTRM = @intFromBool(gate.ctrm) });
}

/// Writes the gate over an EP0 CTR_RX latch the service has not gated: snapshot, then the
/// constant write, then CTRM clear (rules 1 to 3). `epr` is EPR0 as just read with CTR_RX
/// set. Called masked.
fn write_gate(epr: u16, comptime move_tx: bool) void {
    gate.latch_count = Btable.get_rx_count(0);
    gate.latch_epr = epr;
    const tx = move_tx and epr & Epr.ctr_tx != 0;
    gate.ep0 = .gated;
    Epr.write(0, if (tx) epr0_gate_move_tx else epr0_gate);
    if (tx) pending_add(.tx, 0);
    gate.ctrm = false;
    write_cntr();
}

/// An EP0 CTR_RX latch is listened when its SETUP bit or `ep0_expect_data` is set: a stage
/// follows it that the gate protects ("EP0 OUT latches that no stage follows" in
/// docs/design/usb-device.md). `epr` is EPR0 as just read with CTR_RX set. Called masked.
fn listened(epr: u16) bool {
    return epr & Epr.setup != 0 or gate.expect_data;
}

/// Moves an unlistened EP0 OUT latch that `epr`, EPR0 as just read with the gate open,
/// shows: one constant write that clears CTR_RX (and a CTR_TX latched with it, into the
/// pending set) and keeps EP_TYPE CONTROL, CTRM and the gate open, then the record. A
/// SETUP the clear may have taken is recorded as lost: SETUP set with CTR_RX clear after
/// the write, or a count that is not 0 with the latch or after the clear (G6). Called
/// masked, in the section of the read.
fn move_latch(epr: u16) void {
    const count = Btable.get_rx_count(0);
    write_move(epr);
    const after = Epr.read(0);
    const after_count = Btable.get_rx_count(0);
    pending_add(.rx, 0);
    const swallowed = after & Epr.setup != 0 and after & Epr.ctr_rx == 0;
    const overwritten = count != 0 or (after & Epr.ctr_rx == 0 and after_count != 0);
    if (swallowed or overwritten) gate.moved_lost_setup = true;
}

/// The constant write that clears EP0's CTR_RX from `epr` with EP_TYPE CONTROL, and a
/// CTR_TX latched with it, which goes into the pending set. Called masked.
fn write_move(epr: u16) void {
    const tx = epr & Epr.ctr_tx != 0;
    Epr.write(0, if (tx) epr0_move_tx else epr0_move);
    if (tx) pending_add(.tx, 0);
}

/// Writes `ep0_expect_data`. Called masked: the service reads it.
fn write_expect_data(value: bool) void {
    if (is_test) {
        test_usb.expect_data_writes += 1;
        if (test_usb.cs_depth == 0) test_usb.expect_data_unmasked += 1;
    }
    gate.expect_data = value;
}

/// What `gate_or_move` did with EP0's latch.
const LatchAction = enum { none, gated, moved };

/// Gates a listened latch, or moves an unlistened one, that came with the gate open and the
/// service not yet run: the late gate of rule 3, and the check that follows every CTR_RX
/// clear (rule 5). Called masked.
fn gate_or_move() LatchAction {
    if (gate.ep0 != .open) return .none;
    const epr = Epr.read(0);
    if (epr & Epr.ctr_rx == 0) return .none;
    if (!listened(epr)) {
        move_latch(epr);
        return .moved;
    }
    write_gate(epr, false);
    return .gated;
}

/// The longest passes the service makes in one run: a latch that comes after them is left
/// to the next request or to the late gate.
const service_passes = 4;

/// The EP0 gate service, run from vector 36 (and 35) through `irq_share.dispatch`. It
/// writes the gate over a new listened EP0 latch, moves an unlistened one with its record,
/// and moves every other CTR bit into the pending sets; its EPR0 writes are constants
/// (rule 2), and it writes no slot, COUNT, STAT or DTOG and calls nothing in core.
fn gate_service() void {
    const cs = Masked.enter();
    defer cs.leave();
    if (is_test) test_usb.servicing = true;
    defer if (is_test) {
        test_usb.servicing = false;
    };
    var pass: u32 = 0;
    while (pass < service_passes) : (pass += 1) {
        var acted = false;
        const epr0 = Epr.read(0);
        if (epr0 & Epr.ctr_rx != 0 and gate.ep0 == .open) {
            if (listened(epr0)) write_gate(epr0, true) else move_latch(epr0);
            acted = true;
        } else if (epr0 & Epr.ctr_tx != 0) {
            Epr.write(0, if (gate.ep0 == .gated) epr0_gate_move_tx else epr0_control_move_tx);
            pending_add(.tx, 0);
            acted = true;
        }
        var ep: u4 = 1;
        while (ep < gate.endpoints) : (ep += 1) {
            const val = Epr.read(ep);
            // One CTR bit per write and pass: the bit to clear written 0, the other 1, the
            // toggles 0, and EA, EP_TYPE and EP_KIND as read, which only the port writes.
            if (val & Epr.ctr_rx != 0) {
                Epr.write(ep, (val & Epr.rw_mask) | Epr.ctr_tx);
                pending_add(.rx, ep);
                acted = true;
            } else if (val & Epr.ctr_tx != 0) {
                Epr.write(ep, (val & Epr.rw_mask) | Epr.ctr_rx);
                pending_add(.tx, ep);
                acted = true;
            }
        }
        if (!acted) return;
    }
}

/// The longest EP0 OUT from its token's ENDP field to its ACK, under 58 µs at 12 Mb/s
/// ("Merged-stage timing budget" in docs/design/usb-device.md; USB 2.0 §§7.1.18.1, 8.3,
/// 8.4). Provisional until H17 measures it.
const pma_ep0_watch_us = 64;

/// HAL time for the intake's watch, as the USBHS settle wait has it (`usbhs.zig`). The
/// host tests model it.
const watch_clock = if (is_test) struct {
    const Deadline = @TypeOf(test_watch_clock).Deadline;

    fn is_running() bool {
        return test_watch_clock.is_running();
    }

    fn get_ticks() u64 {
        return test_watch_clock.get_ticks();
    }

    fn deadline() Deadline {
        return test_watch_clock.tick_deadline_after_us(pma_ep0_watch_us);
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
        return hal_time.tick_deadline_after(.from_us(pma_ep0_watch_us));
    }
};

/// ISTR helper (field names differ between chips: RST vs RESET)
fn istr_is_reset(istr: Istr) bool {
    return if (@hasField(Istr, "RST")) istr.RST == 1 else istr.RESET == 1;
}

// --- EPR register access and manipulation ---

/// EPR (Endpoint Register) namespace: raw register access and toggle-on-write helpers.
///
/// These CANNOT use MMIO modify() because STAT_TX/RX, DTOG_TX/RX are
/// toggle-on-write, and CTR_TX/RX are write-0-to-clear.
const Epr = struct {
    // Bit positions / masks
    const ea_mask: u16 = 0x000F; // [3:0]   Endpoint Address
    const stat_tx_mask: u16 = 0x0030; // [5:4]   TX Status (toggle)
    const dtog_tx: u16 = 0x0040; // [6]     TX Data Toggle (toggle)
    const ctr_tx: u16 = 0x0080; // [7]     Correct Transfer TX (W0C)
    const ep_kind: u16 = 0x0100; // [8]     Endpoint Kind
    const ep_type_mask: u16 = 0x0600; // [10:9]  Endpoint Type
    const setup: u16 = 0x0800; // [11]    Setup transaction completed (RO)
    const stat_rx_mask: u16 = 0x3000; // [13:12] RX Status (toggle)
    const dtog_rx: u16 = 0x4000; // [14]    RX Data Toggle (toggle)
    const ctr_rx: u16 = 0x8000; // [15]    Correct Transfer RX (W0C)

    // Bits that are read/write (non-toggle, non-W0C): EA, EP_KIND, EP_TYPE
    const rw_mask: u16 = ea_mask | ep_kind | ep_type_mask;

    fn ptr(ep: u4) *volatile u16 {
        return @ptrFromInt(USBD_BASE + @as(usize, ep) * 4);
    }

    fn read(ep: u4) u16 {
        return if (is_test) test_usb.epr_read(ep) else ptr(ep).*;
    }

    fn write(ep: u4, val: u16) void {
        if (is_test) test_usb.epr_write(ep, val) else ptr(ep).* = val;
    }

    /// The STAT toggles that take each named field of `val` to its target.
    fn stat_toggles(val: u16, tx: ?Stat, rx: ?Stat) u16 {
        var toggles: u16 = 0;
        if (tx) |target| toggles |= ((val >> 4 & 0b11) ^ @as(u16, @backingInt(target))) << 4;
        if (rx) |target| toggles |= ((val >> 12 & 0b11) ^ @as(u16, @backingInt(target))) << 12;
        return toggles;
    }

    const Settled = struct {
        /// The register as read after the first write (or at the first read, when
        /// nothing was written).
        r1: u16,
        /// The SIE moved TX or RX between the first read and the first write: a
        /// completion or a SETUP, which the caller accounts for.
        moved_tx: bool = false,
        moved_rx: bool = false,
    };

    /// The software fields of a write computed from `val`, a read of `ep` (rule 7 of
    /// "Merged-stage decision"): a data endpoint keeps EA, EP_TYPE and EP_KIND as read,
    /// which only the port writes; EP0 takes EP_TYPE from the gate, never from the read,
    /// with EA and EP_KIND 0.
    fn fields(ep: u4, val: u16) u16 {
        if (ep != 0) return val & rw_mask;
        return if (gate.ep0 == .gated) 0 else epr0_control;
    }

    /// Takes the named fields to NAK, STALL or DISABLED whatever the SIE moves between
    /// the read and the write ("Status-write decision" in docs/design/usb-device.md):
    /// read, write the toggles, re-read, and correct once from the re-read. Masked, so
    /// that the transient lasts a few EPR accesses (hypothesis S1 there).
    fn settle(ep: u4, tx: ?Stat, rx: ?Stat) Settled {
        if (tx) |target| assert(target != .valid);
        if (rx) |target| assert(target != .valid);
        const cs = Masked.enter();
        defer cs.leave();
        const r0 = read(ep);
        const first = stat_toggles(r0, tx, rx);
        if (first == 0) return .{ .r1 = r0 };
        write(ep, fields(ep, r0) | ctr_tx | ctr_rx | first);
        const r1 = read(ep);
        const second = stat_toggles(r1, tx, rx);
        if (second != 0) write(ep, fields(ep, r1) | ctr_tx | ctr_rx | second);
        return .{
            .r1 = r1,
            .moved_tx = second & stat_tx_mask != 0,
            .moved_rx = second & stat_rx_mask != 0,
        };
    }

    /// Clear CTR_TX (write 0 to the W0C bit, keep CTR_RX as 1), in the register and in
    /// the pending set the service may have moved it to (rule 8).
    fn clear_ctr_tx(ep: u4) void {
        const cs = Masked.enter();
        defer cs.leave();
        const val = read(ep);
        write(ep, fields(ep, val) | ctr_rx);
        pending_clear(.tx, ep);
    }

    /// Clear CTR_RX (write 0 to the W0C bit, keep CTR_TX as 1). On EP0 this ends a hold,
    /// and the same write lifts the gate (rule 5): EP_TYPE CONTROL, then the gate open,
    /// CTRM set, and a latch that came meanwhile gated at once.
    fn clear_ctr_rx(ep: u4) void {
        const cs = Masked.enter();
        defer cs.leave();
        if (ep == 0) {
            gate.ep0 = .open;
            write(0, epr0_control | ctr_tx);
            reopen_gate();
            return;
        }
        const val = read(ep);
        write(ep, fields(ep, val) | ctr_tx);
        pending_clear(.rx, ep);
    }

    /// Clear DTOG_TX by toggling it if currently set.
    fn clear_dtog_tx(ep: u4) void {
        const cs = Masked.enter();
        defer cs.leave();
        const val = read(ep);
        if (val & dtog_tx != 0) {
            write(ep, fields(ep, val) | ctr_tx | ctr_rx | dtog_tx);
        }
    }

    /// Clear DTOG_RX by toggling it if currently set.
    fn clear_dtog_rx(ep: u4) void {
        const cs = Masked.enter();
        defer cs.leave();
        const val = read(ep);
        if (val & dtog_rx != 0) {
            write(ep, fields(ep, val) | ctr_tx | ctr_rx | dtog_rx);
        }
    }

    /// One write from a fresh read that sets one direction's STAT to VALID and, when
    /// `pid` is given, its data toggle to `pid`, writing the toggle bit as 1 only when
    /// the read value differs (toggle on write; the application may initialize it, RM
    /// v2.5 §21.3.6), and both CTR bits as 1 so that neither is cleared. Made only
    /// while the HAL's state says the field is not VALID: nothing but a SETUP moves such
    /// a field, from NAK to NAK ("Status-write decision" in docs/design/usb-device.md).
    /// EP0's EP_TYPE comes from the gate (rule 7); no EP0 TX arm is made under a hold.
    fn arm(ep: u4, dir: Dir, pid: ?u1) void {
        const cs = Masked.enter();
        defer cs.leave();
        arm_from(ep, dir, pid, read(ep));
    }

    /// EP0's RX arm in `publish_rx`: made only when the read the write is computed from
    /// shows CTR_RX clear, so a packet latched before that read is left as it is, DTOG_RX
    /// included ("Arm" in docs/design/usb-device.md). False when the read shows a latch.
    fn arm_rx_unlatched(pid: u1) bool {
        const cs = Masked.enter();
        defer cs.leave();
        const val = read(0);
        // A move record is an unlistened OUT the service cleared after the release check:
        // a latch as well, for a stage the host has finished.
        if (val & ctr_rx != 0 or pending_has(.rx, 0)) return false;
        arm_from(0, .rx, pid, val);
        return true;
    }

    const Dir = enum { rx, tx };

    fn arm_from(ep: u4, dir: Dir, pid: ?u1, val: u16) void {
        const stat_mask: u16, const shift: u4, const dtog: u16 = switch (dir) {
            .rx => .{ stat_rx_mask, 12, dtog_rx },
            .tx => .{ stat_tx_mask, 4, dtog_tx },
        };
        const current: u2 = @truncate((val & stat_mask) >> shift);
        // An isochronous field is only VALID or DISABLED and the SIE never moves it.
        if (is_test and current == @backingInt(Stat.valid) and
            (val & ep_type_mask) >> 9 != @backingInt(EP_Type.iso))
        {
            test_usb.arms_over_valid += 1;
            if (!test_usb.expect_arm_over_valid) @panic("USBD arm over a VALID field");
        }
        const xor_stat: u16 = @as(u16, current ^ @backingInt(Stat.valid)) << shift;
        const xor_dtog: u16 = if (pid) |want| (if (@intFromBool(val & dtog != 0) != want) dtog else 0) else 0;
        write(ep, fields(ep, val) | ctr_tx | ctr_rx | xor_stat | xor_dtog);
    }

    /// Disables both directions of a data endpoint and then clears both CTR bits: the
    /// clear drops a completion that the SIE latched before or during the settle.
    fn disable(ep: u4) void {
        const cs = Masked.enter();
        defer cs.leave();
        _ = settle(ep, .disabled, .disabled);
        write(ep, fields(ep, read(ep)));
        pending_clear(.rx, ep);
        pending_clear(.tx, ep);
    }

    /// Configure an endpoint: set EA, EP_TYPE, clear toggles, set initial status.
    fn configure(ep: u4, ep_type: EP_Type, s_tx: Stat, s_rx: Stat) void {
        const cs = Masked.enter();
        defer cs.leave();
        // First write: set EA and EP_TYPE and clear both CTR bits, which a written zero
        // clears: a completion latched before is not this configuration's. On EP0 it is
        // also a CTR_RX clear, which lifts the gate (rule 5).
        const base: u16 = (@as(u16, ep) & ea_mask) | (@as(u16, @backingInt(ep_type)) << 9);
        if (ep == 0) gate.ep0 = .open;
        write(ep, base);
        pending_clear(.rx, ep);
        pending_clear(.tx, ep);
        if (ep == 0) {
            // The move record goes with the latches the write cleared.
            gate.moved_lost_setup = false;
            reopen_gate();
        }

        _ = settle(ep, s_tx, s_rx);

        // Clear data toggles
        clear_dtog_tx(ep);
        clear_dtog_rx(ep);
    }

    /// The tail of every EP0 CTR_RX clear (rule 5), called masked right after it: the gate
    /// open, CTRM set, and EPR0 read once more so that a latch that came while CTRM was
    /// clear is gated if listened, or moved if not, whether or not setting CTRM raises the
    /// interrupt.
    fn reopen_gate() void {
        gate.ep0 = .open;
        gate.ctrm = true;
        write_cntr();
        _ = gate_or_move();
    }
};

// --- PMA (Packet Memory Area) access helpers ---

/// PMA (Packet Memory Area) namespace: read/write helpers for the shared
/// buffer memory. Each u16 PMA word occupies a u32 slot in CPU address
/// space (2x mapping), same as STM32F103.
const Pma = struct {
    const base: usize = 0x40006000;
    const access_mult: usize = 2;

    /// Read a u16 from PMA at the given PMA byte offset.
    fn read16(pma_offset: u16) u16 {
        if (is_test) return test_usb.pma_read(pma_offset);
        const addr: usize = base + @as(usize, pma_offset) * access_mult;
        const p: *volatile u32 = @ptrFromInt(addr);
        return @truncate(p.*);
    }

    /// Write a u16 to PMA at the given PMA byte offset.
    fn write16(pma_offset: u16, val: u16) void {
        if (is_test) {
            test_usb.accesses += 1;
            test_usb.pma[pma_offset / 2] = val;
            if (pma_offset == Btable.rx_count_offset(0)) test_usb.count0_writes += 1;
            test_usb.run_pma_write_hook(pma_offset);
            return;
        }
        const addr: usize = base + @as(usize, pma_offset) * access_mult;
        const p: *volatile u32 = @ptrFromInt(addr);
        p.* = val;
    }

    /// Copy bytes from CPU memory into PMA.
    fn write_bytes(pma_offset: u16, data: []const u8) void {
        var off = pma_offset;
        var i: usize = 0;
        while (i < data.len) {
            const lo: u16 = data[i];
            const hi: u16 = if (i + 1 < data.len) data[i + 1] else 0;
            write16(off, lo | (hi << 8));
            off += 2;
            i += 2;
        }
    }

    /// Whether the PMA at `pma_offset` still holds `data`: the guard's second sample.
    fn matches(pma_offset: u16, data: []const u8) bool {
        var off = pma_offset;
        var i: usize = 0;
        while (i < data.len) : (i += 2) {
            const word = read16(off);
            if (@as(u8, @truncate(word)) != data[i]) return false;
            if (i + 1 < data.len and @as(u8, @truncate(word >> 8)) != data[i + 1]) return false;
            off += 2;
        }
        return true;
    }

    /// Copy bytes from PMA into CPU memory.
    fn read_bytes(pma_offset: u16, buf: []u8, count: usize) void {
        var off = pma_offset;
        var i: usize = 0;
        while (i < count) {
            const word = read16(off);
            buf[i] = @truncate(word);
            if (i + 1 < count) {
                buf[i + 1] = @truncate(word >> 8);
            }
            off += 2;
            i += 2;
        }
    }
};

// --- BTABLE (Buffer Descriptor Table) ---

/// BTABLE namespace: per-endpoint buffer descriptor access within PMA.
///
/// Layout per endpoint (PMA offsets):
///   +0: TX_ADDR   (u16)
///   +2: TX_COUNT  (u16)
///   +4: RX_ADDR   (u16)
///   +6: RX_COUNT  (u16)
const Btable = struct {
    /// The table has one 8-byte entry per endpoint number, starting at EP0.
    fn tx_addr_offset(ep: u4) u16 {
        return @as(u16, ep) * 8 + 0;
    }
    fn tx_count_offset(ep: u4) u16 {
        return @as(u16, ep) * 8 + 2;
    }
    fn rx_addr_offset(ep: u4) u16 {
        return @as(u16, ep) * 8 + 4;
    }
    fn rx_count_offset(ep: u4) u16 {
        return @as(u16, ep) * 8 + 6;
    }

    fn set_tx_addr(ep: u4, pma_addr: u16) void {
        Pma.write16(tx_addr_offset(ep), pma_addr);
    }
    fn set_tx_count(ep: u4, count: u16) void {
        Pma.write16(tx_count_offset(ep), count);
    }
    fn get_tx_count(ep: u4) u16 {
        return Pma.read16(tx_count_offset(ep)) & 0x03FF;
    }
    fn set_rx_addr(ep: u4, pma_addr: u16) void {
        Pma.write16(rx_addr_offset(ep), pma_addr);
    }

    /// Set RX_COUNT with block size encoding for max receivable bytes.
    /// Uses ceiling division to ensure the hardware allocates at least
    /// `max_size` bytes.
    /// For sizes <= 62: BL_SIZE=0, NUM_BLOCK = ceil(size/2)
    /// For sizes > 62:  BL_SIZE=1, NUM_BLOCK = ceil(size/32) - 1
    fn set_rx_count(ep: u4, max_size: u16) void {
        var val: u16 = 0;
        if (max_size <= 62) {
            val = ((max_size + 1) / 2) << 10;
        } else {
            val = (1 << 15) | ((((max_size + 31) / 32) - 1) << 10);
        }
        Pma.write16(rx_count_offset(ep), val);
    }

    fn get_rx_count(ep: u4) u16 {
        return Pma.read16(rx_count_offset(ep)) & 0x03FF;
    }
};

// --- Endpoint state tracking (mirrors usbfs.zig pattern) ---

const EP_State = struct {
    pma_addr: u16 = 0, // PMA offset for this buffer
    max_size: u16 = 0, // max packet size
    // OUT:
    rx_armed: bool = false,
    rx_limit: u16 = 0,
    rx_last_len: u16 = 0,
    // IN:
    tx_busy: bool = false,
};

fn PerEndpointArray(comptime N: comptime_int) type {
    return [N][2]EP_State; // [ep][dir]
}

fn epn(ep: types.Endpoint.Num) u4 {
    return @backingInt(ep);
}

pub const device_capabilities = capabilities;
const capabilities: usb.DeviceCapabilities = .{
    .max_supported_bcd_usb = .v2_00,
    .max_packet_size0 = 64,
    .max_packet_size = 64,
};

// RM §21.3.6: EP_TYPE is shared by the two directions of one EPR.
fn assign_transfer_type(slot: *?types.TransferType, transfer_type: types.TransferType) error{IncompatibleTransferType}!void {
    if (slot.*) |assigned| {
        if (assigned != transfer_type) return error.IncompatibleTransferType;
    }
    slot.* = transfer_type;
}

test "USBD endpoint directions must agree on the shared transfer type" {
    var slot: ?types.TransferType = null;
    try assign_transfer_type(&slot, .Bulk);
    try assign_transfer_type(&slot, .Bulk);
    try std.testing.expectError(error.IncompatibleTransferType, assign_transfer_type(&slot, .Interrupt));
    try std.testing.expectError(error.IncompatibleTransferType, assign_transfer_type(&slot, .Isochronous));
    try std.testing.expectEqual(.Bulk, slot);
}

const PacketMemoryLayout = struct {
    endpoints: usize = 1,
    sizes: [USB_MAX_ENDPOINTS_COUNT][2]u16 = @splat(@splat(0)),
    transfer_types: [USB_MAX_ENDPOINTS_COUNT]?types.TransferType = @splat(null),
    buffers: u16 = device_capabilities.max_packet_size0,

    fn from_configuration(comptime options: usb.Options, comptime Configuration: type) PacketMemoryLayout {
        // Use DeviceController's string order so driver_info gets the same
        // allocator inputs as it does when generating the on-wire descriptors.
        var alloc = usb.DescriptorAllocator.init(false, &.{});
        _ = alloc.string(if (options.vendor) |id| id.str else if (device_capabilities.default_vendor) |id| id.str else @compileError("USBD requires a vendor ID"));
        _ = alloc.string(if (options.product) |id| id.str else if (device_capabilities.default_product) |id| id.str else @compileError("USBD requires a product ID"));
        _ = alloc.string(options.serial);
        const strings = if (options.runtime_serial != null) alloc.strings ++ .{""} else alloc.strings;
        const config, _ = Configuration.create(options.device_capabilities, strings);
        const desc = config.Descriptor{};
        var layout: PacketMemoryLayout = .{};
        for (@typeInfo(@TypeOf(desc.drv)).@"struct".field_names) |driver_name| {
            const driver = @field(desc.drv, driver_name);
            const fields = @typeInfo(@TypeOf(driver)).@"struct";
            for (fields.field_names, fields.field_types) |name, Field| {
                if (Field != descriptor.Endpoint) continue;
                const ep = @field(driver, name);
                const number = @backingInt(ep.endpoint.num);
                const size = ep.max_packet_size.native();
                if (number == 0 or number >= USB_MAX_ENDPOINTS_COUNT or size == 0 or size > device_capabilities.max_packet_size)
                    @compileError("Endpoint exceeds USBD capabilities");
                assign_transfer_type(&layout.transfer_types[number], ep.attributes.transfer_type) catch
                    @compileError("USBD IN and OUT directions sharing an endpoint number must have the same transfer type");
                layout.endpoints = @max(layout.endpoints, @as(usize, number) + 1);
                layout.sizes[number][@backingInt(ep.endpoint.dir)] = size;
                layout.buffers += aligned_packet_size(size, ep.endpoint.dir);
            }
        }
        return layout;
    }
};

fn validate_endpoint_open(layout: ?PacketMemoryLayout, ep: descriptor.Endpoint) error{LayoutMismatch}!void {
    const declared = layout orelse return;
    const number = epn(ep.endpoint.num);
    if (number != 0 and (declared.sizes[number][@backingInt(ep.endpoint.dir)] != ep.max_packet_size.native() or
        declared.transfer_types[number] != ep.attributes.transfer_type))
        return error.LayoutMismatch;
}

fn needs_endpoint_configuration(current: u16, ep: u4, ep_type: EP_Type, bound: bool) bool {
    // RM §21.3.6: legacy Polled preserves the type selected when the
    // endpoint was first configured. Bound layouts check both fields.
    const address: u16 = ep;
    if (!bound) return current & Epr.ea_mask != address;
    const expected = address | (@as(u16, @backingInt(ep_type)) << 9);
    return current & (Epr.ea_mask | Epr.ep_type_mask) != expected;
}

test "legacy USBD opens both directions of CDC with shared endpoint numbers" {
    const Configuration = usb.Configuration(
        .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50, .unique_endpoints = false },
        .{ .serial = usb.drivers.CDC{} },
    );
    const config, _ = comptime Configuration.create(capabilities, &.{});
    const serial = (config.Descriptor{}).drv.serial;
    try std.testing.expectEqual(serial.ep_notifi.endpoint.num, serial.ep_out.endpoint.num);
    try std.testing.expectEqual(.Interrupt, serial.ep_notifi.attributes.transfer_type);
    try std.testing.expectEqual(.Bulk, serial.ep_out.attributes.transfer_type);

    try validate_endpoint_open(null, serial.ep_notifi);
    try validate_endpoint_open(null, serial.ep_out);

    const number = epn(serial.ep_out.endpoint.num);
    const current = @as(u16, number) | (@as(u16, @backingInt(EP_Type.interrupt)) << 9);
    try std.testing.expect(needs_endpoint_configuration(0, number, .interrupt, false));
    try std.testing.expect(!needs_endpoint_configuration(current, number, .bulk, false));
    try std.testing.expect(needs_endpoint_configuration(current, number, .bulk, true));

    var layout: PacketMemoryLayout = .{};
    layout.sizes[number][@backingInt(types.Dir.out)] = serial.ep_out.max_packet_size.native();
    layout.transfer_types[number] = .Interrupt;
    try std.testing.expectError(error.LayoutMismatch, validate_endpoint_open(layout, serial.ep_out));
}

// RM §21.3: OUT buffers above 62 bytes use 32-byte blocks.
fn aligned_packet_size(size: u16, dir: types.Dir) u16 {
    const alignment: u16 = if (dir == .out and size > 62) 32 else 2;
    return std.mem.alignForward(u16, size, alignment);
}

/// Polled USBD with an application-managed controller. USB-only images can
/// keep this API, using the configured endpoint count as the BTABLE capacity.
pub fn Polled(comptime setup: Setup, comptime cfg: Config) type {
    if (resources.use != .none)
        @compileError("USBD with CAN requires PolledConfigured");
    return polled(setup, cfg, null, null);
}

/// Build the USBD backend and its DeviceController from one configuration.
/// Use the returned Controller type when calling poll.
pub fn PolledConfigured(
    comptime setup: Setup,
    comptime cfg: Config,
    comptime options: usb.Options,
    comptime Configuration: type,
) type {
    const bound_options: usb.Options = comptime blk: {
        var bound = options;
        bound.device_capabilities = device_capabilities;
        break :blk bound;
    };
    const layout = comptime PacketMemoryLayout.from_configuration(bound_options, Configuration);
    return polled(setup, cfg, usb.DeviceController(bound_options, &.{Configuration}), layout);
}

fn polled(
    comptime setup: Setup,
    comptime cfg: Config,
    comptime BoundController: ?type,
    comptime layout: ?PacketMemoryLayout,
) type {
    comptime {
        if (cfg.max_endpoints_count < 1)
            @compileError("USBD max_endpoints_count must include endpoint 0");
        if (cfg.prefer_high_speed)
            @compileError("USBD only supports Full Speed, not High Speed");
        if (cfg.max_endpoints_count > USB_MAX_ENDPOINTS_COUNT)
            @compileError("USBD max_endpoints_count cannot exceed 8");
    }

    const endpoint_count = if (layout) |declared| declared.endpoints else cfg.max_endpoints_count;
    const btable_size: u16 = 8 * endpoint_count;
    const pma_limit = comptime resources.pma_limit();
    comptime {
        if (endpoint_count > cfg.max_endpoints_count)
            @compileError("USB configuration exceeds max_endpoints_count");
        if (layout) |declared| {
            if (btable_size + declared.buffers > pma_limit)
                @compileError("USBD endpoint buffers and BTABLE exceed available packet memory");
        }
    }

    return struct {
        const Self = @This();

        pub const device_capabilities = capabilities;
        pub const Controller = BoundController orelse void;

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

        /// The roots of the USBD placement check that `try_init` exports as
        /// `ch32v_usbd_roots` ("Merged-stage code placement" in docs/design/usb-device.md):
        /// every function entry of the vtable, and the time base's interrupt handler where it
        /// has one. A function pointer with the default calling convention cannot be exported,
        /// so each word is stored as an opaque address.
        const placement_roots: [placement_root_words.len]*const anyopaque linksection(".ch32v_r0wait_roots") =
            placement_root_words[0..placement_root_words.len].*;
        const placement_root_words = blk: {
            const fields = @typeInfo(usb.DeviceInterface.VTable).@"struct".field_names;
            var words: []const *const anyopaque = &.{};
            for (fields) |name| {
                const value = @field(vtable, name);
                switch (@typeInfo(@TypeOf(value))) {
                    .pointer => words = words ++ .{@as(*const anyopaque, @ptrCast(value))},
                    .optional => if (value) |f| {
                        words = words ++ .{@as(*const anyopaque, @ptrCast(f))};
                    },
                    else => {},
                }
            }
            if (!is_test and time.uses_tim2()) words = words ++ .{@as(*const anyopaque, @ptrCast(&time.tim2_handler))};
            break :blk words;
        };

        endpoints: PerEndpointArray(endpoint_count),
        control: usb.ControlRequest = .{},
        /// Set when a SETUP is dispatched; cleared when its transfer completes, stalls,
        /// is retired or a bus reset ends it. EP0 accepts nothing outside it.
        ep0_owned: bool = false,
        /// Which EP0 CTR_RX the port still holds. `.setup`: the dispatched SETUP's, and
        /// the SIE discards another SETUP until it is cleared (CH32FV2x_V3x RM v2.5
        /// §21.2.2). `.data`: a control write's data packet, served under its CTR_RX
        /// ("WCH control-write guard" in docs/design/usb-device.md).
        hold: enum { none, setup, data } = .none,
        /// The DATA PID the next control-write data packet carries: DATA1 after the
        /// SETUP, then alternating per delivered packet (USB 2.0 §8.5.3).
        ep0_rx_pid: u1 = 1,
        /// The length of the published control-write data listen, until its packet
        /// completes.
        ep0_listen: ?u16 = null,
        /// A data listen made under a hold, published after the release.
        ep0_listen_pending: ?u16 = null,
        /// The guarded copy of the current data packet, handed out once by `ep_readv`.
        ep0_rx: [64]u8 = undefined,
        ep0_rx_len: ?u16 = null,
        /// A reply written outside the hold may have overwritten the SETUP latched
        /// meanwhile in the shared EP0 slot: that SETUP is dropped, and the host retries.
        discard_setup: bool = false,
        /// EPR0 as the current hold's first reads took it (the latch snapshot): the DTOG_RX
        /// the pre-release and after-release checks compare against.
        ep0_first: u16 = 0,
        /// Sample 1 of a SETUP, which the pre-release check compares the slot with.
        setup_sample: [8]u8 = undefined,
        /// The length of the data packet the current hold took (its sample 1).
        ep0_sample_len: u16 = 0,
        pma_next: u16, // next free PMA offset
        /// Set while the function is stopped after `ep_retire` or `submission_fault`: `poll`
        /// touches nothing until the hold ends, then starts the function afresh.
        detached: ?usb_detach.Hold = null,
        /// `submission_fault` stopped the function under a configuration that core still
        /// holds: the fresh start tells core through `on_bus_reset` before the pull-up.
        core_stale: bool = false,
        interface: usb.DeviceInterface,

        // Temporary CPU-side buffer for PMA access (PMA cannot be accessed
        // byte-by-byte, so we stage through this).
        // Used for: EP0 OUT reads (re-armed before on_buffer, so PMA may be
        // overwritten), EP0 SETUP reads, and TX writes (ep_writev).
        // Non-EP0 OUT data is read lazily from PMA in ep_readv (the endpoint
        // is NAKed so the PMA buffer remains valid until re-armed).
        staging_buf: [64]u8 = undefined,

        pub fn init(self: *Self) void {
            self.try_init() catch |err| @panic(@errorName(err));
        }

        pub fn try_init(self: *Self) error{ ClockUnavailable, UnsupportedClock }!void {
            // The image installs the dispatcher that runs the EP0 gate service on vector 36
            // only when its root declares it (`can_resources.usbd`), as CAN checks
            // `ch32v_can` in `Instance.init`. The host tests call `init` under a test
            // runner root that cannot declare it.
            comptime {
                if (!is_test and !resources.usbd)
                    @compileError("Declare pub const ch32v_usbd = true in the firmware root to start USBD");
            }
            if (comptime !is_test) {
                comptime {
                    @export(&placement_roots, .{ .name = "ch32v_usbd_roots" });
                }
            }
            if (!time.is_usable()) return error.ClockUnavailable;
            try clocks.enable_usbd_clock();
            clocks.note_claim();
            log.info("USBD init starting", .{});
            self.start();

            // Force a clean disconnect/connect cycle so the host detects
            // a fresh device attach (matches WCH EVT USB_Port_Set pattern).
            usb_port_set(false); // pull-up off, drive D+/D- low (SE0)
            time.delay_us_admitted(20_000); // ~20ms disconnect
            usb_port_set(true); // pins to floating input, pull-up on
        }

        /// Everything `init` does before the attach, and the fresh start after a
        /// controlled detach, whose hold has already kept the pull-up off: every field,
        /// the interface and the PMA cursor start over, and the forced reset in
        /// `usbd_hw_init` disables every endpoint and its flags are cleared before the
        /// pull-up is enabled.
        /// An exit of the placement check: it runs with the device not yet attached.
        noinline fn start(self: *Self) void {
            // USBD cannot withdraw an armed bulk IN, so `ep_retire` can end a session by
            // controlled detach.
            self.interface = .{ .vtable = &vtable, .retire_by_detach = true };
            self.endpoints = @splat(@splat(.{}));
            self.control = .{};
            self.ep0_owned = false;
            self.hold = .none;
            self.reset_ep0_data();
            self.discard_setup = false;
            self.detached = null;
            self.core_stale = false;
            self.pma_next = btable_size;
            {
                // Nothing pending survives the forced reset below, and CTRM stays clear
                // until EP0 is configured.
                const cs = Masked.enter();
                defer cs.leave();
                gate = .{ .late_gates = gate.late_gates, .endpoints = endpoint_count };
            }

            usbd_hw_init();

            // EP0 is required: open OUT then IN.
            self.interface.ep_open(&.{
                .endpoint = .out(.ep0),
                .max_packet_size = .from(64),
                .attributes = .{ .transfer_type = .Control, .usage = .data },
                .interval = 0,
            });
            self.interface.ep_open(&.{
                .endpoint = .in(.ep0),
                .max_packet_size = .from(64),
                .attributes = .{ .transfer_type = .Control, .usage = .data },
                .interval = 0,
            });

            // EP0 stays NAK in both directions until a request needs it. §21.2.2
            // describes SETUP reception independent of STAT_RX; H14 checks it. EP0's
            // configure opened the gate and set CTRM, the only USBD interrupt enabled
            // (rule 9 of "Merged-stage decision"): the poll reads ISTR RESET.

            USB_PERIPH.ISTR.write_raw(0); // clear any flags raised during init
            // The service on vector 36, which `irq_share` enables for it.
            irq_share.attach(.usbd, gate_service);
        }

        fn pma_alloc(self: *Self, alloc_size: u16, dir: types.Dir) u16 {
            const aligned = aligned_packet_size(alloc_size, dir);
            const addr = self.pma_next;
            if (addr + aligned > pma_limit) @panic("USBD packet memory exhausted");
            self.pma_next += aligned;
            return addr;
        }

        fn st(self: *Self, ep_num: types.Endpoint.Num, dir: types.Dir) *EP_State {
            return &self.endpoints[@backingInt(ep_num)][@backingInt(dir)];
        }

        fn on_bus_reset_local(self: *Self) void {
            self.control = .{};
            self.ep0_owned = false;
            self.hold = .none;
            self.reset_ep0_data();
            self.discard_setup = false;
            // Clear state
            inline for (0..endpoint_count) |i| {
                self.endpoints[i][@backingInt(types.Dir.out)].rx_armed = false;
                self.endpoints[i][@backingInt(types.Dir.out)].rx_last_len = 0;
                self.endpoints[i][@backingInt(types.Dir.in)].tx_busy = false;
            }

            // Re-initialize BTABLE register and EP0 buffer descriptors
            USB_PERIPH.BTABLE.write_raw(0);
            const ep0_buf = self.st(.ep0, .out).pma_addr;
            Btable.set_tx_addr(0, ep0_buf);
            Btable.set_tx_count(0, 0);
            Btable.set_rx_addr(0, ep0_buf);
            Btable.set_rx_count(0, 64);

            // Fully re-configure EP0: EA=0, CONTROL type, clear DTOGs. The first write
            // clears both CTR bits: a SETUP or completion latched before the reset is
            // discarded with it, whether or not the reset cleared the register (RM v2.2
            // §21.3.2 reads both ways).
            Epr.configure(0, .control, .nak, .nak);

            // Each data endpoint likewise: both CTR bits cleared and both directions
            // DISABLED, by the port's own write rather than the hardware reset. EA is
            // kept; a disabled endpoint answers nothing.
            inline for (1..endpoint_count) |i| Epr.disable(i);

            // Set DADDR: enable function at address 0
            USB_PERIPH.DADDR.write(.{ .EF = 1, .ADD = 0 });
        }

        fn setup_latched(epr: u16) bool {
            return epr & Epr.ctr_rx != 0 and epr & Epr.setup != 0;
        }

        fn ep0_current(itf: *usb.DeviceInterface) bool {
            const self: *Self = @fieldParentPtr("interface", itf);
            if (!self.ep0_owned or istr_is_reset(USB_PERIPH.ISTR.read())) return false;
            // During a SETUP's hold the latched SETUP is the one being served.
            return self.hold == .setup or !setup_latched(Epr.read(0));
        }

        fn reset_ep0_data(self: *Self) void {
            self.ep0_rx_pid = 1;
            self.ep0_listen = null;
            self.ep0_listen_pending = null;
            self.ep0_rx_len = null;
            set_expect_data(false);
        }

        /// Writes `ep0_expect_data`, which the service reads, masked.
        fn set_expect_data(value: bool) void {
            const cs = Masked.enter();
            defer cs.leave();
            write_expect_data(value);
        }

        /// Withdraws both EP0 responses of a request that is no longer current. Its
        /// core state is dropped by the controller's own currentness check.
        fn retire_ep0(self: *Self) void {
            self.control = .{};
            self.ep0_owned = false;
            self.reset_ep0_data();
            self.st(.ep0, .in).tx_busy = false;
            _ = Epr.settle(0, .nak, .nak);
        }

        /// A write-zero clear of CTR_RX may have consumed the latch of a SETUP that
        /// arrived just before it: the SETUP is gone and cannot be reconstructed from
        /// the shared slot. Detach so the host enumerates afresh; its bus reset
        /// reconfigures EP0. The function stays out of forced reset and keeps its
        /// `irq_share` slot. At the end of the detach interval, before the pull-up returns,
        /// one masked rule-5 clear takes whatever EP0 latched or recorded before or during
        /// it ("Re-enumeration" in docs/design/usb-device.md): both STAT at NAK, CTR_RX
        /// cleared with EP_TYPE CONTROL, the record and `ep0_expect_data` cleared, the gate
        /// open with CTRM set. So it detaches once, with or without a host reset after it.
        fn reenumerate(self: *Self) void {
            log.warn("EP0 SETUP lost on a CTR_RX clear; re-enumerating", .{});
            self.retire_ep0();
            self.discard_setup = false;
            usb_port_set(false);
            time.delay_us_admitted(20_000);
            {
                const cs = Masked.enter();
                defer cs.leave();
                _ = Epr.settle(0, .nak, .nak);
                pending_clear(.rx, 0);
                gate.moved_lost_setup = false;
                write_expect_data(false);
                Epr.clear_ctr_rx(0);
            }
            usb_port_set(true);
        }

        /// The reception whose held EP0 CTR_RX a release clears: a SETUP, or a
        /// control-write data packet, including one refused with STALL.
        const Held = enum { setup, data };

        /// Checks EP0 after a CTR_RX clear that ends a hold ("After the release" in
        /// "Merged-stage decision"). It reads no TX field: no IN is armed under a hold
        /// (rule 4), so TX holds nothing the hold's request published. False when the
        /// request was retired, refused or left to the next poll.
        fn after_release(self: *Self, held: Held) bool {
            const epr = Epr.read(0);
            if (setup_latched(epr)) {
                // A later SETUP is latched and is served on the next poll.
                self.retire_ep0();
                return false;
            }
            // A data packet's reception left the SETUP bit clear, and hardware changes it
            // only while CTR_RX is clear (RM v2.2 §21.3.6): set now, a SETUP arrived
            // before the clear and lost its latch to it.
            if (held == .data and epr & Epr.setup != 0) {
                self.reenumerate();
                return false;
            }
            if (epr & Epr.ctr_rx == 0 and (epr ^ self.ep0_first) & Epr.dtog_rx != 0) {
                // An OUT merged between the pre-release read and the clear, and the clear
                // took its only latch: a packet that passed the gate.
                self.stall_control(.unheld);
                return false;
            }
            if (epr & Epr.ctr_rx != 0) {
                // An OUT completed after the clear with its own latch, which the service
                // has not run for: the listen counts as armed, and the next poll takes the
                // packet, or the record of its move. No EPR is written.
                if (self.ep0_listen_pending) |len| {
                    self.ep0_listen_pending = null;
                    self.ep0_listen = len;
                }
                return false;
            }
            return true;
        }

        /// Ends a control read at its status OUT, withdrawing a chunk still armed; a SETUP
        /// in the withdrawal's window stays latched for the next poll.
        fn end_read(self: *Self) void {
            self.st(.ep0, .in).tx_busy = false;
            _ = Epr.settle(0, .nak, null);
            self.control = .{};
            self.ep0_owned = false;
        }

        /// The pre-release check: what the hold's slot and EPR0 show just before its
        /// CTR_RX is cleared ("Pre-release check" in "Merged-stage decision").
        fn pre_release_check(self: *Self, sample: []const u8) enum { clean, reset, refuse } {
            const epr = Epr.read(0);
            const istr = USB_PERIPH.ISTR.read();
            if (istr_is_reset(istr)) return .reset;
            if (istr.PMAOVR == 1 or istr.ERR == 1) return .refuse;
            // No IN is published under a hold, so a toggle or a slot change is a packet that
            // passed the gate. Nothing is copied into the slot before this check.
            if ((epr ^ self.ep0_first) & Epr.dtog_rx != 0) return .refuse;
            if (!Pma.matches(Pma.read16(Btable.rx_addr_offset(0)), sample)) return .refuse;
            return .clean;
        }

        // --- comptime dispatch helpers ---

        fn call_on_buffer(self: *Self, dir: types.Dir, ep: u4, controller: anytype) void {
            switch (dir) {
                .in => switch (ep) {
                    inline 0...15 => |i| {
                        const num: types.Endpoint.Num = @fromBackingInt(@intCast(i));
                        controller.on_buffer(&self.interface, .{ .num = num, .dir = .in });
                    },
                },
                .out => switch (ep) {
                    inline 0...15 => |i| {
                        const num: types.Endpoint.Num = @fromBackingInt(@intCast(i));
                        controller.on_buffer(&self.interface, .{ .num = num, .dir = .out });
                    },
                },
            }
        }

        // --- Poll loop ---

        // TODO: ISR-driven polling is not yet supported; in_isr is ignored.
        pub fn poll(self: *Self, in_isr: bool, controller: anytype) void {
            if (BoundController) |Bound| {
                if (@TypeOf(controller) != *Bound)
                    @compileError("USBD poll requires the Controller type returned by PolledConfigured");
            }
            Poll(@TypeOf(controller)).run(self, in_isr, controller);
        }

        /// `poll`'s body, one instance per controller type. Its address is a root of the
        /// placement check, and its `comptime` block holds the log-level rule
        /// ("Merged-stage code placement" in docs/design/usb-device.md). Host tests,
        /// which run neither the check nor a firmware log function, leave both out.
        fn Poll(comptime ControllerPtr: type) type {
            return struct {
                const root: *const anyopaque linksection(".ch32v_r0wait_roots") = @ptrCast(&run);

                comptime {
                    if (!is_test) {
                        @export(&root, .{ .name = "ch32v_usbd_poll_root_" ++ @typeName(ControllerPtr) });
                        check_log_levels(@typeInfo(ControllerPtr).pointer.child);
                    }
                }

                noinline fn run(self: *Self, in_isr: bool, controller: ControllerPtr) void {
                    self.poll_body(in_isr, controller);
                }
            };
        }

        /// The log-level rule: on the USBD path, the `debug` calls of usbd and core's control
        /// code and each bound driver's normal-path calls must compile out, unless every log
        /// call reaches MicroZig's `no_op_log`.
        fn check_log_levels(comptime C: type) void {
            if (std.options.logFn == microzig.no_op_log) return;
            if (!@hasDecl(C, "log_paths"))
                @compileError("USBD log-level rule: the controller " ++ @typeName(C) ++ " has no log_paths");
            const paths = [_]std.log.ScopeLevel{.{ .scope = .usb_dev, .level = .debug }} ++ C.log_paths[0..C.log_paths.len].*;
            for (paths) |path| {
                if (std.log.logEnabled(path.level, path.scope))
                    @compileError("USBD log-level rule: scope " ++ @tagName(path.scope) ++ " logs at " ++
                        @tagName(path.level) ++ " on the USBD path; set it quieter in log_scope_levels, or use microzig.no_op_log");
            }
        }

        fn poll_body(self: *Self, in_isr: bool, controller: anytype) void {
            _ = in_isr;
            if (self.detached) |hold| {
                if (hold.expired()) {
                    const core_stale = self.core_stale;
                    self.start();
                    // Before the fresh attachment can dispatch, as after a bus reset.
                    if (core_stale) controller.on_bus_reset(&self.interface);
                    usb_port_set(true);
                }
                return;
            }
            const istr = USB_PERIPH.ISTR.read();

            if (istr_is_reset(istr)) {
                USB_PERIPH.ISTR.write_raw(~ISTR_RST);
                set_address(&self.interface, 0);
                self.on_bus_reset_local();
                controller.on_bus_reset(&self.interface);
            }

            if (istr.PMAOVR == 1) {
                log.warn("PMA overrun", .{});
                // The overrun cannot be tied to one endpoint (CH32FV2x_V3x RM v2.5
                // §21.3.3, PMAOVR): an owned EP0 transfer is retired before any
                // completion latched with it is handled.
                if (self.ep0_owned) self.stall_control(.unheld);
                USB_PERIPH.ISTR.write_raw(~ISTR_PMAOVR);
            }

            if (istr.CTR == 1 or pending_any() != 0) {
                self.handle_ctr(controller);
                // A revoked lifetime ends the poll before any flag write. A detach holds
                // the function in reset, and a reset is taken first by the next poll.
                if (!self.interface.live()) return;
            }

            if (istr.SUSP == 1) {
                USB_PERIPH.ISTR.write_raw(~ISTR_SUSP);
            }

            // An ERR is kept while EPR0 shows an untaken latch, so that its first reads see a
            // failed packet left over the slot ("ERR" in "Merged-stage decision").
            if (istr.ERR == 1 and Epr.read(0) & Epr.ctr_rx == 0) {
                USB_PERIPH.ISTR.write_raw(~ISTR_ERR);
            }

            // Clear SOF/ESOF so they don't accumulate
            if (istr.SOF == 1 or istr.ESOF == 1) {
                USB_PERIPH.ISTR.write_raw(~(ISTR_SOF | ISTR_ESOF));
            }
        }

        fn handle_ctr(self: *Self, controller: anytype) void {
            // The register first, then the pending sets (rule 8 of "Merged-stage
            // decision"): a bit moves only from the register to a pending set, so the
            // register read first cannot miss it. One endpoint per poll, lowest first.
            const istr = USB_PERIPH.ISTR.read();
            var candidates: u32 = pending_any();
            if (istr.CTR == 1) candidates |= @as(u32, 1) << istr.EP_ID;
            if (candidates == 0) return;
            const ep: u4 = @intCast(@ctz(candidates));

            if (ep >= endpoint_count) return;
            if (ep == 0) return self.handle_ep0(controller);

            const val = Epr.read(ep);
            const rx = val & Epr.ctr_rx != 0 or pending_has(.rx, ep);
            const tx = val & Epr.ctr_tx != 0 or pending_has(.tx, ep);

            if (rx) {
                // SETUP or OUT
                const is_setup = (val & Epr.setup) != 0;
                Epr.clear_ctr_rx(ep);

                if (is_setup) {
                    // Control requests are served on EP0 only (`handle_ep0`); the
                    // core opens no other control endpoint.
                    if (tx) {
                        Epr.clear_ctr_tx(ep);
                    }
                    return;
                } else {
                    self.handle_out(ep, controller);
                    if (!self.interface.live()) return;
                }
            }

            if (tx) {
                Epr.clear_ctr_tx(ep);
                self.handle_in(ep, controller);
            }
        }

        /// What `handle_ep0`'s opening section decided from its one read of EPR0.
        const Ep0Action = union(enum) {
            none,
            /// A move record, taken: whether its latch may have taken a SETUP with it.
            record: bool,
            setup,
            data,
            in,
        };

        fn handle_ep0(self: *Self, controller: anytype) void {
            switch (ep0_opening()) {
                .none => {},
                // A CTR_TX or a latch still in the register waits for the next poll.
                .record => |lost| self.handle_out0(lost),
                .setup => self.handle_setup(controller),
                .data => self.handle_data0(controller),
                .in => {
                    Epr.clear_ctr_tx(0);
                    self.handle_in(0, controller);
                },
            }
        }

        /// `handle_ep0`'s opening section ("Poll" in "EP0 OUT latches that no stage
        /// follows", and its opening-read decision table): one masked read of EPR0, the late
        /// move or the late release from it, the record, and the choice of handler from the
        /// same read. A latch it chooses a handler for is one no move clears.
        fn ep0_opening() Ep0Action {
            const cs = Masked.enter();
            defer cs.leave();
            const val = Epr.read(0);
            const rx = val & Epr.ctr_rx != 0;
            // CTR_RX clear under the gate: a bus reset the next poll's reset branch
            // completes.
            if (gate.ep0 == .gated and !rx) return .none;
            if (rx and !listened(val)) {
                if (gate.ep0 == .open) {
                    // The late move: the service has not run for the latch.
                    move_latch(val);
                    gate.late_gates += 1;
                } else late_release(val);
            }
            if (pending_has(.rx, 0)) {
                const lost = gate.moved_lost_setup;
                pending_clear(.rx, 0);
                gate.moved_lost_setup = false;
                return .{ .record = lost };
            }
            if (rx) return if (val & Epr.setup != 0) .setup else .data;
            if (val & Epr.ctr_tx != 0 or pending_has(.tx, 0)) return .in;
            return .none;
        }

        /// Releases a gated data latch whose listen a retirement or a refusal ended before
        /// the poll took it: a rule-5 clear written from `val`, the opening read, then the
        /// gate open, CTRM set and EPR0 read once more, and the record. Only a SETUP bit set
        /// with CTR_RX clear in that read is a lost SETUP: a data latch's count is its
        /// packet's (G1). Called masked.
        fn late_release(val: u16) void {
            // The gate opens with the write that types EP0 CONTROL, as in `Epr.clear_ctr_rx`.
            gate.ep0 = .open;
            write_move(val);
            gate.ctrm = true;
            write_cntr();
            pending_add(.rx, 0);
            const after = Epr.read(0);
            if (after & Epr.ctr_rx == 0) {
                if (after & Epr.setup != 0) gate.moved_lost_setup = true;
            } else if (listened(after)) {
                write_gate(after, false);
            } else move_latch(after);
        }

        const IntakeResult = union(enum) { taken: u16, refused, reset };

        /// The intake of an EP0 latch, SETUP or data, the backstop of "Merged-stage
        /// decision": the late gate, the first reads, sample 1 into `dst`, and the watch.
        /// `.refused` leaves the refusal (STALL under the hold, then the release) to the
        /// caller; `.reset` leaves the latch to the reset branch.
        fn intake(self: *Self, comptime held: Held, listen: u16, dst: []u8) IntakeResult {
            {
                // The late gate (rule 3): the service has not run for this latch, which
                // is listened. The data listen is then taken.
                const cs = Masked.enter();
                defer cs.leave();
                if (gate_or_move() == .gated) gate.late_gates += 1;
                if (held == .data) write_expect_data(false);
            }
            const snap = gate.latch_epr;
            const count = gate.latch_count;
            self.ep0_first = snap;
            const fresh = Epr.read(0);
            const istr = USB_PERIPH.ISTR.read();
            if (istr_is_reset(istr)) return .reset;
            const snap_ok = switch (held) {
                // SETUP forces DATA1 (RM v2.5 §21.2.2 (4)) and writes eight bytes.
                .setup => setup_latched(snap) and snap & Epr.dtog_rx != 0 and count == 8,
                // One completion toggles DTOG_RX past the listened PID.
                .data => snap & Epr.ctr_rx != 0 and snap & Epr.setup == 0 and
                    @intFromBool(snap & Epr.dtog_rx != 0) == self.ep0_rx_pid ^ 1 and
                    count <= listen and count <= dst.len,
            };
            if (!snap_ok or fresh & Epr.ctr_rx == 0 or (fresh ^ snap) & (Epr.setup | Epr.dtog_rx) != 0 or
                istr.PMAOVR == 1 or istr.ERR == 1) return .refused;

            const len: u16 = if (held == .setup) 8 else count;
            const rx_addr = Pma.read16(Btable.rx_addr_offset(0));
            Pma.read_bytes(rx_addr, dst, len);
            if (!watch(snap, rx_addr, dst[0..len])) return .refused;
            return .{ .taken = len };
        }

        /// Repeats one masked iteration until `pma_ep0_watch_us` has passed since sample 1
        /// ended. Any change refuses: a packet decided before the gate completes within the
        /// interval, and its bytes reach the slot before its toggle (G4). False without
        /// HAL time: a packet in flight could otherwise be delivered.
        fn watch(first: u16, rx_addr: u16, sample: []const u8) bool {
            if (!watch_clock.is_running()) return false;
            const end = watch_clock.deadline();
            while (watch_clock.is_running()) {
                // Decided before the iteration, so the last one runs after the interval.
                const passed = if (end.check(watch_clock.get_ticks())) |_| false else |_| true;
                if (!watch_unchanged(first, rx_addr, sample)) return false;
                if (passed) return true;
            }
            return false;
        }

        fn watch_unchanged(first: u16, rx_addr: u16, sample: []const u8) bool {
            const cs = Masked.enter();
            defer cs.leave();
            const epr = Epr.read(0);
            const istr = USB_PERIPH.ISTR.read();
            if ((epr ^ first) & (Epr.ctr_rx | Epr.setup | Epr.dtog_rx) != 0) return false;
            if (istr_is_reset(istr) or istr.PMAOVR == 1 or istr.ERR == 1) return false;
            // COUNT0_RX is not read: a NAKed OUT can rewrite it under the gate (G1).
            return Pma.matches(rx_addr, sample);
        }

        fn handle_setup(self: *Self, controller: anytype) void {
            // Copy the SETUP while its CTR_RX is held: CH32FV2x_V3x RM v2.5 §21.2.2
            // discards another SETUP until it is cleared, and the gate keeps a data OUT
            // out of the slot (§21.3.6, EPTYPE).
            const taken = self.intake(.setup, 8, &self.setup_sample);
            const setup_pkt: types.SetupPacket = @bitCast(self.setup_sample);

            // A CTR_TX left from the previous request is not this request's IN.
            if (Epr.read(0) & Epr.ctr_tx != 0 or pending_has(.tx, 0)) Epr.clear_ctr_tx(0);
            // SETUP forced NAK in both directions and DATA1 (§21.2.2). Repeat the NAK
            // so nothing armed for the old request survives.
            _ = Epr.settle(0, .nak, .nak);
            self.st(.ep0, .in).tx_busy = false;
            self.st(.ep0, .out).rx_last_len = 0;
            self.reset_ep0_data();

            switch (taken) {
                .taken => {},
                .reset => return self.retire_ep0(),
                .refused => {
                    // A packet reached the slot: the current request ends with STALL
                    // ("Refusal" in "Merged-stage decision").
                    self.discard_setup = false;
                    self.stall_control(.held);
                    _ = self.release(.setup, null);
                    return;
                },
            }

            if (self.discard_setup) {
                self.discard_setup = false;
                self.stall_control(.held);
            } else {
                self.control.setup(&setup_pkt);
                self.ep0_owned = true;
                self.hold = .setup;
                controller.on_setup_req(&self.interface, &setup_pkt);
                // An IN asked for under the hold released it in `ep_writev`, and its path
                // refused, retired or answered the request or left it to the poll: a second
                // CTR_RX clear would take a latch that came after the first, and a STALL
                // would land on a request the host may have moved past.
                if (self.hold == .none) return;
                // A detach or a reset revoked the configuration inside the request: no
                // STALL or EP0 tail ("Exiting a revoked SETUP" in
                // docs/design/usb-device.md). A detach's forced reset disabled EP0 and
                // nothing more is touched. After a reset only this SETUP's hold is
                // released, so that the next poll's reset branch does not find it again.
                if (!self.interface.live()) {
                    if (self.interface.lifetime == .detached) return;
                    Epr.clear_ctr_rx(0);
                    self.hold = .none;
                    return;
                }
                if (!ep0_current(&self.interface)) {
                    self.retire_ep0();
                } else if (self.control.needs_stall()) self.stall_control(.held);
            }

            _ = self.release(.setup, null);
        }

        /// Releases the held EP0 CTR_RX with a CTR_RX-only clear, then publishes the RX
        /// arm the request recorded under the hold. The arm is not combined with the
        /// release: the manual gives no priority between a SETUP and that write (bench
        /// check H14), and a separate write can be checked afterwards. `held` names
        /// the reception whose CTR_RX is released. The pre-release check runs first. `tx`:
        /// the IN asked for under the hold, whose bytes (none for a status IN) and count
        /// are written into EP0's TX buffer after a clean pre-release check and before
        /// the clear, while the gate keeps the slot (**Release before an IN**). True when
        /// the request is still owned and passed every check.
        fn release(self: *Self, held: Held, tx: ?[]const u8) bool {
            const sample: []const u8 = switch (held) {
                .setup => &self.setup_sample,
                .data => self.ep0_rx[0..self.ep0_sample_len],
            };
            switch (self.pre_release_check(sample)) {
                .clean => if (tx) |chunk| {
                    Pma.write_bytes(Pma.read16(Btable.tx_addr_offset(0)), chunk);
                    Btable.set_tx_count(0, @intCast(chunk.len));
                },
                // The reset branch clears the CTR_RX left here, and lifts the gate.
                .reset => {
                    self.retire_ep0();
                    self.hold = .none;
                    return false;
                },
                .refuse => self.stall_control(.held),
            }
            Epr.clear_ctr_rx(0);
            self.hold = .none;
            if (!self.after_release(held) or !self.ep0_owned) return false;
            if (self.ep0_listen_pending) |len| {
                self.ep0_listen_pending = null;
                self.ep0_listen = len;
                // `ep_listen` set `ep0_expect_data` when it recorded the listen.
                self.publish_rx(self.ep0_rx_pid, false);
            }
            return true;
        }

        /// Arms EP0 RX at `pid` in one write from a fresh read. A SETUP latched across
        /// that write retires the request and is answered with STALL, not dispatched:
        /// the write was computed from a read taken before the SETUP, so it can have
        /// reopened VALID and changed DTOG_RX after the SETUP set them, and an OUT
        /// accepted through that VALID shares the slot with the SETUP's bytes. The arm,
        /// the check and the withdrawal run masked, so that a stale arm is withdrawn
        /// before its first token can be decided ("Status-write decision"). `data_listen`:
        /// a data listen published outside a hold, which sets `ep0_expect_data` in the
        /// arm's masked section.
        fn publish_rx(self: *Self, pid: u1, data_listen: bool) void {
            if (!ep0_current(&self.interface)) return;
            const cs = Masked.enter();
            defer cs.leave();
            if (data_listen) write_expect_data(true);
            // Armed only from a read with CTR_RX clear, the one the write is computed from:
            // a packet already latched is left for the next poll, which the recorded
            // listen or status OUT serves.
            if (!Epr.arm_rx_unlatched(pid)) return;
            const after = Epr.read(0);
            if (setup_latched(after)) {
                _ = Epr.settle(0, null, .nak);
                self.retire_ep0();
                self.discard_setup = true;
            } else if (after & Epr.ctr_rx != 0) {
                // A packet completed across the arm. The arm wrote no DTOG_RX toggle, as
                // the read matched, and the completion toggled it: the register holds
                // what `handle_data0` expects. RX is withdrawn and the packet left.
                _ = Epr.settle(0, null, .nak);
            }
        }

        /// A control write's data packet, served under its CTR_RX through the intake
        /// ("WCH control-write guard" and "Merged-stage decision" in
        /// docs/design/usb-device.md).
        fn handle_data0(self: *Self, controller: anytype) void {
            const listen = self.ep0_listen.?;
            self.ep0_listen = null;

            const count = switch (self.intake(.data, listen, &self.ep0_rx)) {
                .taken => |n| n,
                // A reset retires the capture; its branch clears the CTR_RX left here.
                .reset => return self.retire_ep0(),
                .refused => {
                    self.ep0_sample_len = 0;
                    self.stall_control(.held);
                    _ = self.release(.data, null);
                    return;
                },
            };

            self.ep0_sample_len = count;
            self.ep0_rx_len = count;
            self.ep0_rx_pid ^= 1;
            _ = self.control.out_packet();
            self.hold = .data;
            self.call_on_buffer(.out, 0, controller);
            self.ep0_rx_len = null;
            // As in `handle_setup`: an IN asked for under the hold already released it.
            if (self.hold == .none) return;
            if (!self.interface.live()) {
                // As for a revoked SETUP (`handle_setup`).
                if (self.interface.lifetime == .detached) return;
                Epr.clear_ctr_rx(0);
                self.hold = .none;
                return;
            }
            if (!ep0_current(&self.interface)) {
                self.retire_ep0();
            } else if (self.control.needs_stall()) self.stall_control(.held);
            _ = self.release(.data, null);
        }

        /// The record of a moved EP0 OUT, one that is not a SETUP or a listened data
        /// packet: a control read's status OUT is the one expected. Its latch is already
        /// clear, so nothing here clears CTR_RX. `lost`: the move or the late release saw
        /// a SETUP the clear may have taken. A SETUP latched now came after the moved OUT
        /// (§21.3.6): the moved OUT's request is ended before it is dispatched.
        fn handle_out0(self: *Self, lost: bool) void {
            if (lost) {
                self.reenumerate();
                return;
            }
            if (setup_latched(Epr.read(0))) {
                // Served on the next poll.
                self.retire_ep0();
                return;
            }
            if (self.ep0_owned and self.control.direction == .in and self.control.answered) {
                // The read is complete; a reply still armed is withdrawn. A SETUP in
                // the withdrawal's window stays latched for the next poll.
                self.end_read();
                return;
            }
            if (self.ep0_owned) self.stall_control(.unheld);
        }

        fn handle_out(self: *Self, ep: u4, controller: anytype) void {
            const len = Btable.get_rx_count(ep);

            const num: types.Endpoint.Num = @fromBackingInt(@intCast(ep));
            const st_out = self.st(num, .out);

            if (!st_out.rx_armed) return;

            // Don't copy from PMA here — leave data in PMA until ep_readv.
            // The endpoint is NAKed below, so hardware won't overwrite it.
            const n: usize = @min(@as(usize, len), @as(usize, st_out.max_size));

            st_out.rx_armed = false;
            st_out.rx_last_len = @intCast(n);
            // NAK until re-armed
            _ = Epr.settle(ep, null, .nak);

            self.call_on_buffer(.out, ep, controller);
        }

        fn handle_in(self: *Self, ep: u4, controller: anytype) void {
            const num: types.Endpoint.Num = @fromBackingInt(@intCast(ep));
            const st_in = self.st(num, .in);

            if (!st_in.tx_busy) return;

            st_in.tx_busy = false;
            // NAK until next write
            _ = Epr.settle(ep, .nak, null);

            if (ep == 0) {
                if (!self.ep0_owned) return;
                if (self.control.direction == .out) {
                    // Status IN of a no-data request. Only the pending address is
                    // committed; EP0 OUT stays closed.
                    if (ep0_current(&self.interface) and @hasDecl(@TypeOf(controller.*), "on_ep0_status_in"))
                        controller.on_ep0_status_in(&self.interface);
                    self.control = .{};
                    self.ep0_owned = false;
                    return;
                }
                // A control-read data packet: its status OUT is already armed.
            }

            self.call_on_buffer(.in, ep, controller);
        }

        // --- VTable functions ---

        fn set_address(_: *usb.DeviceInterface, addr: u7) void {
            log.debug("set_address to {}", .{addr});
            USB_PERIPH.DADDR.write(.{ .EF = 1, .ADD = addr });
        }

        /// Refuses the owned EP0 request with STALL in both directions (USB 2.0 §§8.5.3.4,
        /// 9.2.7; CH32FV2x_V3x RM v2.5 §21.3.6, STAT_TX/RX). `held`: under a hold, where
        /// the SIE discards a SETUP (§21.2.2 (4)). `unheld`: a SETUP B can land in the
        /// settle's window; the STALL was A's, so B is left at NAK to the next poll. The
        /// settle, the check and the withdrawal run masked, so that B's first token
        /// cannot be decided on A's STALL ("Status-write decision").
        fn stall_control(self: *Self, scope: enum { held, unheld }) void {
            self.control = .{};
            self.ep0_owned = false;
            self.reset_ep0_data();
            self.st(.ep0, .in).tx_busy = false;
            const cs = Masked.enter();
            defer cs.leave();
            const settled = Epr.settle(0, .stall, .stall);
            if (scope == .unheld and (setup_latched(settled.r1) or setup_latched(Epr.read(0))))
                self.retire_ep0();
        }

        fn ep_close_all(itf: *usb.DeviceInterface) void {
            const self: *Self = @fieldParentPtr("interface", itf);
            // CH32FV2x_V3x RM v2.5 §21.3.6, USBD_EPRx: STAT_TX/RX Disabled
            // prevents transactions on the old configuration. The settle leaves no
            // field at STALL when a completion lands in its window.
            for (1..endpoint_count) |i| {
                const ep: u4 = @intCast(i);
                _ = Epr.settle(ep, .disabled, .disabled);
                Epr.clear_ctr_tx(ep);
                Epr.clear_ctr_rx(ep);
                self.st(@fromBackingInt(ep), .in).tx_busy = false;
                self.st(@fromBackingInt(ep), .out).rx_armed = false;
                self.st(@fromBackingInt(ep), .out).rx_last_len = 0;
            }
        }

        fn ep_open(itf: *usb.DeviceInterface, desc_ptr: *const descriptor.Endpoint) void {
            const self: *Self = @fieldParentPtr("interface", itf);
            const desc = desc_ptr.*;
            const e = desc.endpoint;
            const ep_i: u4 = epn(e.num);
            if (ep_i >= endpoint_count) @panic("USBD endpoint is outside the configured BTABLE");
            log.debug("ep_open ep{} dir={}", .{ ep_i, e.dir });

            const mps: u16 = desc.max_packet_size.native();
            if (mps == 0 or mps > 64) @panic("USBD endpoint has an invalid packet size");
            validate_endpoint_open(layout, desc) catch
                @panic("USBD endpoint differs from the bound controller layout");

            const out_st = self.st(e.num, .out);
            const in_st = self.st(e.num, .in);

            // Allocate PMA buffers on first open
            if (ep_i == 0) {
                // EP0 shares a single buffer for TX and RX
                if (out_st.pma_addr == 0 and out_st.max_size == 0) {
                    const buf_addr = self.pma_alloc(64, .out);
                    out_st.pma_addr = buf_addr;
                    out_st.max_size = 64;
                    in_st.pma_addr = buf_addr;
                    in_st.max_size = 64;

                    Btable.set_tx_addr(0, buf_addr);
                    Btable.set_tx_count(0, 0);
                    Btable.set_rx_addr(0, buf_addr);
                    Btable.set_rx_count(0, 64);

                    Epr.configure(0, .control, .nak, .nak);
                }
            } else {
                // Non-EP0: separate TX and RX buffers
                if (e.dir == .out and out_st.max_size == 0) {
                    const buf_addr = self.pma_alloc(mps, e.dir);
                    out_st.pma_addr = buf_addr;
                    out_st.max_size = mps;

                    Btable.set_rx_addr(ep_i, buf_addr);
                    Btable.set_rx_count(ep_i, mps);
                }
                if (e.dir == .in and in_st.max_size == 0) {
                    const buf_addr = self.pma_alloc(mps, e.dir);
                    in_st.pma_addr = buf_addr;
                    in_st.max_size = mps;

                    Btable.set_tx_addr(ep_i, buf_addr);
                    Btable.set_tx_count(ep_i, 0);
                }

                // Determine EP type
                const ep_type: EP_Type = switch (desc.attributes.transfer_type) {
                    .Control => .control,
                    .Isochronous => .iso,
                    .Bulk => .bulk,
                    .Interrupt => .interrupt,
                };

                // Configure EPR with the endpoint type
                // We need to read current EPR to check if already configured
                const cur = Epr.read(ep_i);
                if (needs_endpoint_configuration(cur, ep_i, ep_type, layout != null)) {
                    Epr.configure(ep_i, ep_type, .nak, .nak);
                }

                // Set the appropriate direction to desired state.
                // The host can configure again without a bus reset (SET_CONFIGURATION), so an
                // endpoint may be opened while a packet from its previous configuration is still
                // armed. The NAK withdraws that packet; the software state has to follow, or
                // the next ep_listen panics and the next ep_writev refuses the data.
                // The data toggle goes back to DATA0 as well: SET_CONFIGURATION resets it on
                // the host's side (USB 2.0, 9.1.1.5), and `Epr.configure` above clears it only
                // the first time the endpoint is opened.
                // That packet may also have completed already without `poll` having seen it:
                // `poll` takes one endpoint per call, lowest number first, so the request on
                // EP0 that leads here is handled before a completion pending on this
                // endpoint. Clear the completion flag: left set, it would be taken for the
                // new configuration's first packet, which `handle_in` would then withdraw
                // and report sent, and `handle_out` would report with the old length.
                switch (e.dir) {
                    .out => {
                        _ = Epr.settle(ep_i, null, .nak);
                        Epr.clear_dtog_rx(ep_i);
                        Epr.clear_ctr_rx(ep_i);
                        out_st.rx_armed = false;
                        out_st.rx_last_len = 0;
                    },
                    .in => {
                        _ = Epr.settle(ep_i, .nak, null);
                        Epr.clear_dtog_tx(ep_i);
                        Epr.clear_ctr_tx(ep_i);
                        in_st.tx_busy = false;
                    },
                }
            }
        }

        fn ep_listen(itf: *usb.DeviceInterface, ep_num: types.Endpoint.Num, len: types.PacketLength) void {
            log.debug("ep_listen ep{} len={}", .{ ep_num, len });
            const self: *Self = @fieldParentPtr("interface", itf);

            if (ep_num == .ep0) {
                // One control-write data packet. Under a hold the arm is recorded and
                // published after the release (`release`).
                if (!ep0_current(itf)) return;
                self.control.listen();
                if (!self.control.out_data) return;
                const limit: u16 = @intCast(@min(@as(usize, len), self.ep0_rx.len));
                if (self.hold != .none) {
                    self.ep0_listen_pending = limit;
                    // Set before the release can lift the gate for the packet.
                    set_expect_data(true);
                } else {
                    self.ep0_listen = limit;
                    self.publish_rx(self.ep0_rx_pid, true);
                }
                return;
            }

            const ep_i: u4 = epn(ep_num);
            if (ep_i >= endpoint_count)
                @panic("ep_listen called for invalid endpoint");

            const st_out = self.st(ep_num, .out);
            if (st_out.max_size == 0)
                @panic("ep_listen called for endpoint with no buffer allocated");
            if (st_out.rx_armed)
                @panic("ep_listen called while OUT endpoint already armed");

            self.arm_out(ep_num, len);
        }

        /// Arms one listen of `len` on an unarmed data OUT endpoint at its current
        /// DTOG_RX, dropping the length of a packet reported and not read.
        fn arm_out(self: *Self, ep_num: types.Endpoint.Num, len: types.PacketLength) void {
            const ep_i: u4 = epn(ep_num);
            const st_out = self.st(ep_num, .out);
            const limit: u16 = @intCast(@min(@as(usize, st_out.max_size), @as(usize, @intCast(len))));
            st_out.rx_limit = limit;
            st_out.rx_armed = true;
            st_out.rx_last_len = 0;

            // Prepare BTABLE RX count and set RX to VALID
            Btable.set_rx_count(ep_i, limit);
            Epr.arm(ep_i, .rx, null);
        }

        fn ep_readv(itf: *usb.DeviceInterface, ep_num: types.Endpoint.Num, data: []const []u8) types.PacketLength {
            const self: *Self = @fieldParentPtr("interface", itf);
            const ep_i: u4 = epn(ep_num);
            const st_out = self.st(ep_num, .out);

            var remaining: []const u8 = if (ep_i == 0) blk: {
                // The guarded copy, once (`handle_data0`).
                const len = self.ep0_rx_len orelse return 0;
                self.ep0_rx_len = null;
                break :blk self.ep0_rx[0..len];
            } else blk: {
                const want: usize = @as(usize, st_out.rx_last_len);
                st_out.rx_last_len = 0;
                // The data is still in PMA (the endpoint is NAKed, so safe).
                const rx_addr = Pma.read16(Btable.rx_addr_offset(ep_i));
                Pma.read_bytes(rx_addr, &self.staging_buf, want);
                break :blk self.staging_buf[0..want];
            };
            var copied: usize = 0;

            for (data) |dst| {
                if (remaining.len == 0) break;
                const n = @min(dst.len, remaining.len);
                @memcpy(dst[0..n], remaining[0..n]);
                remaining = remaining[n..];
                copied += n;
            }

            return @intCast(copied);
        }

        fn ep_writev(itf: *usb.DeviceInterface, ep_num: types.Endpoint.Num, vec: []const []const u8) types.PacketLength {
            log.debug("ep_writev called for ep{} with {} chunks", .{ ep_num, vec.len });
            const self: *Self = @fieldParentPtr("interface", itf);
            assert(vec.len > 0);

            const ep_i: u4 = epn(ep_num);
            if (ep_i >= endpoint_count) @panic("USBD endpoint is outside the configured BTABLE");

            const st_in = self.st(ep_num, .in);
            if (st_in.max_size == 0)
                @panic("ep_writev called for endpoint with no buffer allocated");

            if (ep_num != .ep0) {
                // Nothing is armed for a revoked configuration. A reset already latched
                // revokes it here, and the next poll's reset branch retires it.
                if (!itf.live()) return 0;
                if (istr_is_reset(USB_PERIPH.ISTR.read())) {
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
                if (!ep0_current(itf)) return 0;
                // An IN asked for under a hold comes after the hold's release.
                if (self.hold != .none) return self.release_then_in(vec);
            }

            const w = self.gather(st_in.max_size, vec);

            // Write to PMA
            const tx_addr = Pma.read16(Btable.tx_addr_offset(ep_i));
            Pma.write_bytes(tx_addr, self.staging_buf[0..w]);
            Btable.set_tx_count(ep_i, @intCast(w));

            st_in.tx_busy = true;
            if (ep_num != .ep0) {
                Epr.arm(ep_i, .tx, null);
                return @intCast(w);
            }

            // Outside a hold: a later reply chunk, a terminating ZLP, or a status IN asked
            // for after the hold. The arm, the check and the withdrawal run masked
            // ("Status-write decision" in docs/design/usb-device.md).
            const cs = Masked.enter();
            defer cs.leave();
            // The status IN of a no-data request or control write is DATA1 (USB 2.0
            // §8.5.3), written here rather than left to the DATA1 a SETUP forces. The gate
            // is left as it is: a SETUP gated since `ep0_current`'s read keeps EP0 BULK,
            // and the check below withdraws the arm.
            Epr.arm(0, .tx, if (self.control.direction == .out) 1 else null);

            if (setup_latched(Epr.read(0))) {
                // A SETUP latched across this write. TX and RX share the EP0 slot, so
                // the copy above may have overwritten it: drop it and let the host retry.
                _ = Epr.settle(0, .nak, null);
                st_in.tx_busy = false;
                if (w != 0) self.discard_setup = true;
                self.retire_ep0();
                return 0;
            }

            self.control.reply();
            return @intCast(w);
        }

        /// Gathers `vec` into the staging buffer, up to `max` bytes.
        fn gather(self: *Self, max: u16, vec: []const []const u8) usize {
            var w: usize = 0;
            for (vec) |chunk| {
                if (w >= max) break;
                const n = @min(chunk.len, @as(usize, max) - w);
                @memcpy(self.staging_buf[w .. w + n], chunk[0..n]);
                w += n;
            }
            return w;
        }

        /// The IN asked for under a hold (**Release before an IN** in
        /// docs/design/usb-device.md): a control write's or a no-data request's zero-length
        /// status IN, or a control read's first reply chunk or zero-length reply. The
        /// pre-release check runs first; a read's chunk is copied into the slot under the
        /// gated hold; the release ends the hold; and only a request those checks keep is
        /// armed, outside the hold. Publishing it under the hold would let the host's next
        /// stage merge into the held CTR_RX, whose clear erases its only latch.
        /// `control.answered` is set only by an arm that stays VALID, and the chunk's
        /// length is returned exactly then; every other path returns 0.
        fn release_then_in(self: *Self, vec: []const []const u8) types.PacketLength {
            const st_in = self.st(.ep0, .in);
            const read = self.control.direction == .in;
            const w: usize = if (read) self.gather(st_in.max_size, vec) else 0;
            const chunk = self.staging_buf[0..w];
            if (!self.release(self.hold_reception(), chunk)) return 0;
            // The reply check's compare, unmasked so that the masked section stays a few
            // register accesses long: the slot against the chunk copied into it.
            const slot_kept = w == 0 or Pma.matches(Pma.read16(Btable.tx_addr_offset(0)), chunk);
            const armed = arm: {
                const cs = Masked.enter();
                defer cs.leave();
                // EPR0, the record and ISTR in one masked section (rule 8).
                const epr = Epr.read(0);
                const record = pending_has(.rx, 0);
                const istr = USB_PERIPH.ISTR.read();
                if (setup_latched(epr)) {
                    // A SETUP latched since the release: its bytes came after the copy, so
                    // they are its own. Served by the next poll, with no `discard_setup`.
                    self.retire_ep0();
                    break :arm false;
                }
                if (istr_is_reset(istr)) {
                    // The next poll's reset branch.
                    self.retire_ep0();
                    break :arm false;
                }
                // An OUT where the host owes IN tokens, acknowledged at NAK (S3). A status
                // IN is armed and the poll refuses the request from the record; a read's
                // reply is not, and `handle_out0` refuses the read, whose reply is not
                // `answered`.
                const out = epr & Epr.ctr_rx != 0 or record;
                if (out and read) break :arm false;
                if (w != 0 and (!slot_kept or istr.ERR == 1 or istr.PMAOVR == 1)) {
                    // A failed reply check: a packet wrote the slot after the pre-release
                    // check, with no latch to show for it.
                    self.stall_control(.unheld);
                    break :arm false;
                }
                st_in.tx_busy = true;
                // DATA1: the DATA1 a read's SETUP forced (§21.2.2 (4)), and a status IN's
                // by USB 2.0 §8.5.3. EP_TYPE CONTROL from the open gate.
                Epr.arm_from(0, .tx, 1, epr);
                // The post-write check.
                const after = Epr.read(0);
                const after_record = pending_has(.rx, 0);
                const after_istr = if (w != 0) USB_PERIPH.ISTR.read() else istr;
                if (setup_latched(after)) {
                    // A SETUP latched across the write. A non-empty reply was VALID across
                    // its reception: it is dropped, as for a later chunk (rule 4).
                    _ = Epr.settle(0, .nak, null);
                    if (w != 0) self.discard_setup = true;
                    self.retire_ep0();
                    break :arm false;
                }
                if (read and (after & Epr.ctr_rx != 0 or after_record)) {
                    // An OUT after the reply's write: withdrawn, and left to the poll.
                    _ = Epr.settle(0, .nak, null);
                    st_in.tx_busy = false;
                    break :arm false;
                }
                if (w != 0 and (after_istr.ERR == 1 or after_istr.PMAOVR == 1)) {
                    _ = Epr.settle(0, .nak, null);
                    self.stall_control(.unheld);
                    break :arm false;
                }
                self.control.reply();
                break :arm true;
            };
            if (!armed) return 0;
            // A read's status OUT is DATA1 (USB 2.0 §8.5.3).
            if (read) self.publish_rx(1, false);
            return @intCast(w);
        }

        /// The reception whose CTR_RX the current hold keeps.
        fn hold_reception(self: *const Self) Held {
            return switch (self.hold) {
                .setup => .setup,
                .data => .data,
                .none => unreachable,
            };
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
        /// an endpoint at the NAK firmware or the SIE set, and returns success. An ISTR
        /// RESET latched at entry, or after the OUT call's last write, returns
        /// `Unavailable` with nothing more written.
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
                // packet is armed, or taken with its CTR_TX still latched.
                .in => if (self.st(ep.num, .in).tx_busy) {
                    self.stop();
                    return error.Detached;
                },
                .out => {
                    const ep_i: u4 = epn(ep.num);
                    if (!self.st(ep.num, .out).rx_armed) {
                        // A reported packet at the NAK `handle_out` settled: drop it and
                        // listen again.
                        self.arm_out(ep.num, replacement.?);
                    } else {
                        // The SIE set STAT_RX NAK with CTR_RX at an accepted packet
                        // (RM v2.5 §21.2.2), and the gate service may have moved CTR_RX
                        // into the pending set: both are read together.
                        const accepted = blk: {
                            const cs = Masked.enter();
                            defer cs.leave();
                            break :blk Epr.read(ep_i) & Epr.ctr_rx != 0 or pending_has(.rx, ep_i);
                        };
                        // Nothing accepted: the listen is kept.
                        if (!accepted) return;
                        // Scrub it. DTOG_RX keeps the toggle the SIE advanced.
                        Epr.clear_ctr_rx(ep_i);
                        Epr.arm(ep_i, .rx, null);
                    }
                    if (bus_reset_latched()) return error.Unavailable;
                },
            }
        }

        fn bus_reset_latched() bool {
            return istr_is_reset(USB_PERIPH.ISTR.read());
        }

        /// Holds the function in forced reset with every interrupt masked, clears the
        /// interrupt flags and removes the pull-up (CH32FV2x_V3x RM v2.5 §21.2.2, item 3,
        /// and §§21.3.1, 21.3.2). The forced reset disables every endpoint; no EPR,
        /// BTABLE or PMA word is touched, and `start` rebuilds them.
        /// An exit of the placement check: the device is detached from the bus.
        noinline fn stop(self: *Self) void {
            {
                const cs = Masked.enter();
                defer cs.leave();
                gate.ctrm = false;
                gate.ep0 = .open;
                gate.rx_pending = 0;
                gate.tx_pending = 0;
                gate.moved_lost_setup = false;
                USB_PERIPH.CNTR.write(.{ .FRES = 1, .PDWN = 0 });
            }
            irq_share.detach(.usbd);
            USB_PERIPH.ISTR.write_raw(0);
            usb_port_set(false);
            self.ep0_owned = false;
            self.hold = .none;
            self.core_stale = false;
            self.detached = .begin(usb_detach.pma_hold_us);
        }

        // --- USB port control (matches WCH EVT USB_Port_Set) ---

        /// An exit of the placement check: it runs only while the device is detached or
        /// attaching.
        noinline fn usb_port_set(enable: bool) void {
            if (is_test) test_usb.port_set(enable) else hw_port_set(enable);
        }

        fn hw_port_set(enable: bool) void {
            // Ensure GPIO port clocks are enabled before configuring pins
            setup.dm_pin.enable_clock();
            setup.dp_pin.enable_clock();

            if (enable) {
                // Set D-/D+ to floating input so USB peripheral drives them
                setup.dm_pin.set_input_mode(.floating);
                setup.dp_pin.set_input_mode(.floating);
                // Enable D+ internal 1.5K pull-up. Write zero to preserve the
                // W1C lock-up cause (RM §33.2.1).
                extend.modify(.{ .USBDPU = 1 });
            } else {
                // Disable D+ pull-up
                extend.modify(.{ .USBDPU = 0 });
                // Drive D-/D+ low as push-pull outputs → SE0 = disconnect
                setup.dm_pin.set_output_mode(.general_purpose_push_pull, .max_2MHz);
                setup.dp_pin.set_output_mode(.general_purpose_push_pull, .max_2MHz);
                setup.dm_pin.put(0);
                setup.dp_pin.put(0);
            }
        }

        // --- HW init ---

        fn usbd_hw_init() void {
            // 1. Power up: clear PDWN while keeping FRES asserted.
            //    Reset value of CNTR is 0x0003 (FRES | PDWN).
            USB_PERIPH.CNTR.write(.{ .FRES = 1, .PDWN = 0 });

            // 2. Wait for analog transceiver startup (tSTARTUP >= 1us)
            time.delay_us_admitted(2); // 2us with margin

            // 3. Clear FRES to release USB from reset.
            //    EPR registers are held at 0 while FRES=1, so all
            //    endpoint configuration must happen AFTER this point.
            USB_PERIPH.CNTR.write(.{ .FRES = 0, .PDWN = 0 });

            // 4. Clear all interrupt flags
            USB_PERIPH.ISTR.write_raw(0);

            // 5. Set BTABLE = 0 (BTABLE at start of PMA)
            USB_PERIPH.BTABLE.write_raw(0);

            // 6. Enable function at address 0
            USB_PERIPH.DADDR.write(.{ .EF = 1, .ADD = 0 });

            // 7. Zero out the BTABLE area in PMA
            inline for (0..btable_size / 2) |i| {
                Pma.write16(@intCast(i * 2), 0);
            }
        }
    };
}

// --- Host register model for tests ---

/// ISTR as the HAL reads it (CH32FV2x_V3x RM v2.5 §21.3.3, USBD_ISTR).
const TestIstr = packed struct(u16) {
    EP_ID: u4 = 0,
    DIR: u1 = 0,
    reserved: u3 = 0,
    ESOF: u1 = 0,
    SOF: u1 = 0,
    RST: u1 = 0,
    SUSP: u1 = 0,
    WKUP: u1 = 0,
    ERR: u1 = 0,
    PMAOVR: u1 = 0,
    CTR: u1 = 0,
};

/// CNTR as the HAL writes it (CH32FV2x_V3x RM v2.5 §21.3.1, USBD_CNTR).
const TestCntr = packed struct(u16) {
    FRES: u1 = 0,
    PDWN: u1 = 0,
    reserved: u8 = 0,
    RESETM: u1 = 0,
    reserved2: u4 = 0,
    CTRM: u1 = 0,
};

/// A transaction the SIE completes on its own, between two HAL register accesses.
const TestEvent = union(enum) {
    /// SETUP on EP0: RM v2.5 §21.2.2 forces NAK in both directions and DATA1, and
    /// discards the SETUP while CTR_RX is still set.
    setup: [8]u8,
    /// The host takes the armed EP0 IN packet.
    in_done,
    /// The host sends an EP0 OUT packet at the PID DTOG_RX expects (`offer_out`).
    out_done: []const u8,
    /// The host sends an EP0 OUT packet at `pid`. A PID that differs from DTOG_RX is a
    /// retransmission (USB 2.0 §8.6.4).
    out_pid: struct { pid: u1, bytes: []const u8 },
    /// A packet that writes `bytes` into the EP0 slot and does not complete; with `err` it
    /// fails, as a CRC error does, and sets ISTR ERR (RM v2.5 §21.2.2 (3)).
    out_partial: struct { bytes: []const u8, err: bool = false },
    /// The completion of an EP0 OUT whose token the SIE decided on before the gate: it is
    /// written, ACKed and toggles DTOG_RX whatever EP_TYPE now says (G4), merged under a held
    /// CTR_RX.
    out_inflight: []const u8,
    /// The host takes the armed IN packet of a data endpoint.
    ep_in_done: u4,
    /// The host sends an OUT packet to a data endpoint, accepted only at STAT_RX VALID.
    ep_out_done: struct { ep: u4, bytes: []const u8 },
};

/// Where a hook on an EPR write fires: the `skip + 1`th write to `ep` whose STAT
/// toggle bits are not zero.
const TestStatHook = struct { ep: u4, event: TestEvent, skip: u32 = 0 };

/// One EPR write as the register model saw it: both fields after the write, and
/// whether the HAL had interrupts masked.
const TestStatLog = struct { ep: u4, tx: Stat, rx: Stat, masked: bool };

/// One EPR0 write: the value written, the gate state and CTRM's copy when it was made,
/// STAT_TX after it, whether interrupts were masked and whether the gate service made it.
const TestEpr0Write = struct { value: u16, gate: Gate, ctrm: bool, tx: Stat, masked: bool, service: bool };

/// An action at the `nth` access of one kind, counted from the arming.
const TestAccessHook = struct { nth: u32 = 1, action: *const fn () void };

/// The USBD registers, BTABLE and PMA as the HAL accesses them: EPR STAT and DTOG
/// toggle on write, CTR clears on a written zero (RM v2.5 §21.3.6, USBD_EPRx), and ISTR
/// flags clear on a written zero (§21.3.3).
var test_usb: struct {
    epr: [8]u16 = @splat(0),
    pma: [256]u16 = @splat(0),
    /// Latched ISTR flags other than CTR, EP_ID and DIR, which follow the EPRs.
    flags: u16 = 0,
    CNTR: struct {
        raw: u16 = 0,

        fn write(self: *@This(), value: TestCntr) void {
            test_usb.accesses += 1;
            self.raw = @bitCast(value);
            if (value.FRES == 0) return test_usb.poke();
            // A forced reset raises RESET and disables every endpoint (RM v2.5 §21.2.2,
            // item 3 and its note; §21.3.1, FRES), as `init` relies on.
            test_usb.epr0_at_fres = test_usb.epr[0];
            test_usb.flags |= ISTR_RST;
            test_usb.epr = @splat(0);
        }

        fn read(self: *const @This()) TestCntr {
            return @bitCast(self.raw);
        }
    } = .{},
    DADDR: microzig.mmio.Mmio(packed struct(u16) {
        ADD: u7 = 0,
        EF: u1 = 0,
        reserved: u8 = 0,
    }) = .{ .raw = 0 },
    BTABLE: microzig.mmio.Mmio(packed struct(u16) { v: u16 = 0 }) = .{ .raw = 0 },
    ISTR: struct {
        pub const underlying_type = TestIstr;

        fn read(_: *@This()) TestIstr {
            test_usb.accesses += 1;
            defer if (!test_usb.servicing) @TypeOf(test_usb).run_hook(&test_usb.on_istr_read);
            var istr: TestIstr = @bitCast(test_usb.flags);
            for (test_usb.epr, 0..) |epr, ep| {
                if (epr & (Epr.ctr_rx | Epr.ctr_tx) == 0) continue;
                istr.CTR = 1;
                istr.EP_ID = @intCast(ep);
                istr.DIR = @intFromBool(epr & Epr.ctr_rx != 0);
                break;
            }
            return istr;
        }

        fn write_raw(_: *@This(), value: u16) void {
            test_usb.accesses += 1;
            test_usb.flags &= value;
        }
    } = .{},

    /// Delivered just after HAL EPR read number `after_reads` (counted from the arming).
    after_read: ?struct { reads: u32, event: TestEvent } = null,
    /// Delivered just before the next EPR0 write that clears CTR_RX, the service's move
    /// included.
    before_rx_clear: ?TestEvent = null,
    /// Delivered just before the next EPR write that makes STAT_RX or STAT_TX VALID.
    before_valid: ?struct { dir: enum { rx, tx }, event: TestEvent } = null,
    /// Runs just after the `nth` HAL read of the PMA halfword at byte offset `offset`
    /// (counted from the arming): a SIE event or a write the test places inside a copy.
    on_pma_read: ?struct { offset: u16, nth: u32 = 1, action: *const fn () void } = null,
    /// The same, just after the `nth` HAL write of that halfword: a packet the test places
    /// inside a reply's copy into the slot.
    on_pma_write: ?struct { offset: u16, nth: u32 = 1, action: *const fn () void } = null,
    /// Which held CTR_RX a SETUP is accepted over. The manual documents the discard
    /// only for a SETUP's own CTR_RX (RM v2.5 §21.2.2); the rest is H14 in the design.
    accept_setup_over: enum { nothing, out, anything } = .nothing,
    discarded_setups: usize = 0,
    detaches: usize = 0,
    /// The D+ pull-up is on.
    attached: bool = false,
    /// ISTR flags and whether any EPR held a CTR flag when the pull-up was last enabled.
    flags_at_attach: u16 = 0,
    ctr_at_attach: bool = false,
    /// EPR0 just before the last forced reset.
    epr0_at_fres: u16 = 0,
    /// HAL reads and writes of the EPRs, ISTR, CNTR and the PMA.
    accesses: usize = 0,
    /// HAL reads and writes of the EPRs alone.
    epr_reads: usize = 0,
    epr_writes: usize = 0,
    /// HAL writes of the data endpoints' EPRs, the gate service's excluded.
    data_epr_writes: usize = 0,
    /// Delivered just before the matching EPR write whose STAT toggle bits are not
    /// zero: the point between a helper's read and its write.
    before_stat_write: ?TestStatHook = null,
    /// The same, delivered just after that write.
    after_stat_write: ?TestStatHook = null,
    /// How deep the HAL's test build has masked interrupts.
    cs_depth: u32 = 0,
    /// Times interrupts were unmasked with EP0 at STALL in both directions over a
    /// latched SETUP. Under a hold that is the refused SETUP's own STALL; outside one
    /// the SETUP is a later request B, whose first token could get A's STALL.
    unmasked_stall_over_setup: usize = 0,
    /// Arms the HAL made over a field that read VALID, on an endpoint that is not
    /// isochronous: the arm's not-VALID assertion ("Status-write decision" in
    /// docs/design/usb-device.md). Such an arm panics unless `expect_arm_over_valid`
    /// is set, so that only a test that trips the assertion on purpose survives it.
    arms_over_valid: usize = 0,
    expect_arm_over_valid: bool = false,
    /// Both fields of each EPR write, as they stood after it.
    stat_log: [64]TestStatLog = undefined,
    stat_log_len: usize = 0,
    /// The IN packets the host took, each endpoint's in order.
    ins: [16]struct { ep: u4, len: u16, first: ?u8 } = undefined,
    ins_len: usize = 0,
    /// SETUPs the SIE ignored because STAT_RX was DISABLED (RM v2.5 §21.3.6).
    ignored_setups: usize = 0,

    // --- The gate ("Merged-stage host tests" in docs/design/usb-device.md) ---

    /// At STAT_RX NAK on a CONTROL-typed EP0, an OUT whose PID matches DTOG_RX is
    /// acknowledged (hypothesis S3): merged under a held CTR_RX, an ordinary completion
    /// otherwise.
    nak_acks_out: bool = true,
    /// A BULK-typed EP0 at NAK acknowledges OUTs as a CONTROL one does (G1 false).
    bulk_gate_fails: bool = false,
    /// An OUT NAKed by a BULK-typed EP0 rewrites COUNT0_RX, with `nak_count` or the
    /// packet's length (G1).
    bulk_nak_writes_count: bool = true,
    nak_count: ?u16 = null,
    /// How many OUTs merge under one held CTR_RX (S5); a further one is NAKed.
    merges_per_hold: ?u32 = null,
    merges: u32 = 0,
    /// OUTs to EP0 the SIE NAKed, and SETUPs a BULK-typed EP0 ignored (§21.3.6).
    naks: usize = 0,
    bulk_ignored_setups: usize = 0,
    /// The request on line 36 is raised once per new CTR latch with CTRM set, instead of
    /// while CTRM and ISTR CTR are both set (the two readings of rule 9).
    irq_edge: bool = false,
    /// The CTR bits the line last saw, for `irq_edge`.
    edge_seen: u32 = 0,
    /// The gate service is running: its accesses fire no access hook.
    servicing: bool = false,
    /// Runs just after the `nth` HAL read of EPR `hook_ep`, or the `nth` HAL write of EPR0,
    /// or the `nth` HAL read of ISTR (the service's accesses not counted).
    on_epr_read: ?TestAccessHook = null,
    hook_ep: u4 = 0,
    /// Runs just after every read of EPR `hook_ep` that the gate service makes, while set.
    on_service_epr_read: ?*const fn () void = null,
    on_epr0_write: ?TestAccessHook = null,
    on_istr_read: ?TestAccessHook = null,
    /// Delivered just after the next EPR0 write that clears CTR_RX.
    after_rx_clear: ?TestEvent = null,
    /// Every EPR0 write.
    epr0_log: [128]TestEpr0Write = undefined,
    epr0_log_len: usize = 0,
    /// EPR writes computed from a read that the HAL made unmasked, on any endpoint.
    unmasked_writes: usize = 0,

    // --- EP0 OUT latches that no stage follows ---

    /// A SETUP delivered while a non-SETUP EP0 CTR_RX is held writes its eight bytes into
    /// the slot and COUNT0_RX 8, leaving CTR_RX, SETUP, DTOG and STAT as they were (G6).
    setup_over_held_out: bool = false,
    /// With `setup_over_held_out`: the host sees a handshake for that SETUP. Clear, it is
    /// counted with the discarded SETUPs, which the host retries.
    setup_over_held_out_acked: bool = false,
    /// With `setup_over_held_out`, the SETUP form: over any held EP0 CTR_RX the SETUP also
    /// does what RM v2.5 §21.2.2 (4) gives a received SETUP, DTOG_RX and DTOG_TX to DATA1
    /// and both STAT to NAK, and leaves CTR_RX and SETUP as they were (§21.3.6), the form
    /// H18's slow-foreground case recorded.
    setup_over_held_out_form: enum { bytes, setup } = .bytes,
    setups_over_held_out: usize = 0,
    /// An OUT to EP0 at STAT_RX STALL latches as one at NAK does, a part the design has
    /// not probed.
    out_at_stall_latches: bool = false,
    /// The HAL's writes of `ep0_expect_data`, and those it made unmasked.
    expect_data_writes: usize = 0,
    expect_data_unmasked: usize = 0,

    // --- Re-enumeration ---

    /// Runs once in the next detach interval, while the pull-up is off.
    during_detach: ?*const fn () void = null,
    /// The SIE takes the detach for the start of a bus reset and sets ISTR RESET, a part
    /// the design has not probed.
    detach_sets_reset: bool = false,
    /// The HAL's writes of EP0's RX count word in the BTABLE.
    count0_writes: usize = 0,
    /// A bus reset the SIE sets on its own clears the endpoint registers and DADDR (the
    /// reading of RM v2.2 §21.3.2 that "USBD discards a SETUP whose CTR_RX the bus reset
    /// cleared" uses).
    reset_clears_regs: bool = false,

    /// Each endpoint's CTR_RX and CTR_TX, two bits per endpoint.
    fn ctr_bits(self: *const @This()) u32 {
        var bits: u32 = 0;
        for (self.epr, 0..) |epr, ep| {
            if (epr & Epr.ctr_rx != 0) bits |= @as(u32, 1) << @intCast(2 * ep);
            if (epr & Epr.ctr_tx != 0) bits |= @as(u32, 2) << @intCast(2 * ep);
        }
        return bits;
    }

    /// The USBD request on line 36 after an SIE event or a CNTR write: CTRM and ISTR CTR,
    /// both set (rule 9 of "Merged-stage decision").
    fn poke(self: *@This()) void {
        const now = self.ctr_bits();
        const rose = now & ~self.edge_seen != 0;
        self.edge_seen = now;
        if (self.CNTR.read().CTRM == 0 or now == 0) return;
        if (self.irq_edge and !rose) return;
        irq_share.testing.raise(.usb_lp_can1_rx0);
    }

    fn run_hook(slot: *?TestAccessHook) void {
        const hook = &(slot.* orelse return);
        hook.nth -= 1;
        if (hook.nth != 0) return;
        const action = hook.action;
        slot.* = null;
        action();
    }

    /// Writes `bytes` byte by byte into the PMA from byte offset `addr`.
    fn write_pma_bytes(self: *@This(), addr: u16, bytes: []const u8) void {
        for (bytes, 0..) |b, i| {
            const word = &self.pma[(addr + i) / 2];
            word.* = if ((addr + i) % 2 == 0) (word.* & 0xFF00) | b else (word.* & 0x00FF) | (@as(u16, b) << 8);
        }
    }

    /// An accepted EP0 OUT writes its payload and its two CRC bytes into the slot, within
    /// the 64 bytes, and its length into COUNT0_RX.
    fn write_ep0_packet(self: *@This(), bytes: []const u8) void {
        const rx_addr = self.pma[Btable.rx_addr_offset(0) / 2];
        var packet: [66]u8 = undefined;
        @memcpy(packet[0..bytes.len], bytes);
        packet[bytes.len] = 0xCC;
        packet[bytes.len + 1] = 0xCC;
        self.write_pma_bytes(rx_addr, packet[0..@min(bytes.len + 2, 64)]);
        self.set_count0(@intCast(bytes.len));
    }

    fn set_count0(self: *@This(), count: u16) void {
        const rx_count = &self.pma[Btable.rx_count_offset(0) / 2];
        rx_count.* = (rx_count.* & ~@as(u16, 0x3FF)) | (count & 0x3FF);
    }

    /// The host sends an OUT at `pid` to EP0 (RM v2.5 §21.2.2 (3) and the merged-stage
    /// table in docs/design/usb-device.md).
    fn offer_out(self: *@This(), pid: u1, bytes: []const u8) void {
        const ep0 = &self.epr[0];
        const dtog: u1 = @intFromBool(ep0.* & Epr.dtog_rx != 0);
        const bulk = ep0.* & Epr.ep_type_mask == 0;
        const held = ep0.* & Epr.ctr_rx != 0;
        switch (stat_of(ep0.*, .rx)) {
            .disabled => return,
            .stall => if (!self.out_at_stall_latches) return,
            .valid => {
                if (pid == dtog) self.complete_out(0, bytes);
                return;
            },
            .nak => {},
        }
        if (bulk and !self.bulk_gate_fails) {
            self.naks += 1;
            if (self.bulk_nak_writes_count) self.set_count0(self.nak_count orelse @intCast(bytes.len));
            return;
        }
        // The other PID is acknowledged and changes nothing (G5).
        if (pid != dtog) return;
        if (!self.nak_acks_out) {
            self.naks += 1;
            return;
        }
        if (held) {
            if (self.merges_per_hold) |most| if (self.merges >= most) {
                self.naks += 1;
                return;
            };
            self.merges += 1;
            self.write_ep0_packet(bytes);
            ep0.* ^= Epr.dtog_rx;
            return;
        }
        self.write_ep0_packet(bytes);
        ep0.* = ((ep0.* & ~Epr.setup) | Epr.ctr_rx) ^ Epr.dtog_rx;
    }

    fn pma_read(self: *@This(), pma_offset: u16) u16 {
        self.accesses += 1;
        const value = self.pma[pma_offset / 2];
        if (self.on_pma_read) |*hook| if (hook.offset == pma_offset) {
            hook.nth -= 1;
            if (hook.nth == 0) {
                const action = hook.action;
                self.on_pma_read = null;
                action();
            }
        };
        return value;
    }

    fn run_pma_write_hook(self: *@This(), pma_offset: u16) void {
        const hook = if (self.on_pma_write) |*h| h else return;
        if (hook.offset != pma_offset) return;
        hook.nth -= 1;
        if (hook.nth != 0) return;
        const action = hook.action;
        self.on_pma_write = null;
        action();
    }

    fn epr_read(self: *@This(), ep: u4) u16 {
        self.accesses += 1;
        self.epr_reads += 1;
        const value = self.epr[ep];
        if (self.servicing) {
            if (ep == self.hook_ep) if (self.on_service_epr_read) |action| action();
            return value;
        }
        if (ep == self.hook_ep) run_hook(&self.on_epr_read);
        if (self.after_read) |*hook| {
            hook.reads -= 1;
            if (hook.reads == 0) {
                const event = hook.event;
                self.after_read = null;
                self.deliver(event);
            }
        }
        return value;
    }

    /// The event of a STAT-write hook that matches this write, consumed.
    fn take_stat_hook(slot: *?TestStatHook, ep: u4, value: u16) ?TestEvent {
        const hook = &(slot.* orelse return null);
        if (hook.ep != ep or value & (Epr.stat_tx_mask | Epr.stat_rx_mask) == 0) return null;
        if (hook.skip > 0) {
            hook.skip -= 1;
            return null;
        }
        const event = hook.event;
        slot.* = null;
        return event;
    }

    fn epr_write(self: *@This(), ep: u4, value: u16) void {
        self.accesses += 1;
        self.epr_writes += 1;
        if (ep != 0 and !self.servicing) self.data_epr_writes += 1;
        // The service's only EPR0 CTR_RX clear is a move, which the hook also places.
        if (ep == 0 and value & Epr.ctr_rx == 0) {
            if (self.before_rx_clear) |event| {
                self.before_rx_clear = null;
                self.deliver(event);
            }
        }
        if (self.servicing) return self.apply_write(ep, value);
        if (ep == 0) {
            if (self.before_valid) |hook| {
                const mask: u16, const shift: u4 = switch (hook.dir) {
                    .rx => .{ Epr.stat_rx_mask, 12 },
                    .tx => .{ Epr.stat_tx_mask, 4 },
                };
                if (((self.epr[0] ^ value) & mask) >> shift == @backingInt(Stat.valid)) {
                    self.before_valid = null;
                    self.deliver(hook.event);
                }
            }
        }
        const after = take_stat_hook(&self.after_stat_write, ep, value);
        if (take_stat_hook(&self.before_stat_write, ep, value)) |event| self.deliver(event);
        if (self.cs_depth == 0) self.unmasked_writes += 1;
        self.apply_write(ep, value);
        if (self.stat_log_len < self.stat_log.len) {
            self.stat_log[self.stat_log_len] = .{
                .ep = ep,
                .tx = stat_of(self.epr[ep], .tx),
                .rx = stat_of(self.epr[ep], .rx),
                .masked = self.cs_depth > 0,
            };
            self.stat_log_len += 1;
        }
        if (after) |event| self.deliver(event);
        if (ep == 0 and value & Epr.ctr_rx == 0) {
            if (self.after_rx_clear) |event| {
                self.after_rx_clear = null;
                self.deliver(event);
            }
        }
        if (ep == 0) run_hook(&self.on_epr0_write);
    }

    fn apply_write(self: *@This(), ep: u4, value: u16) void {
        const toggles = Epr.stat_tx_mask | Epr.dtog_tx | Epr.stat_rx_mask | Epr.dtog_rx;
        const old = self.epr[ep];
        self.epr[ep] = (value & Epr.rw_mask) | ((old ^ value) & toggles) |
            (old & value & (Epr.ctr_tx | Epr.ctr_rx)) | (old & Epr.setup);
        if (ep == 0 and self.epr[0] & Epr.ctr_rx == 0) self.merges = 0;
        self.edge_seen &= self.ctr_bits();
        if (ep == 0 and self.epr0_log_len < self.epr0_log.len) {
            self.epr0_log[self.epr0_log_len] = .{
                .value = value,
                .gate = gate.ep0,
                .ctrm = gate.ctrm,
                .tx = stat_of(self.epr[0], .tx),
                .masked = self.cs_depth > 0,
                .service = self.servicing,
            };
            self.epr0_log_len += 1;
        }
    }

    /// Runs where the HAL unmasks interrupts, the point at which a pending USB interrupt
    /// is taken.
    fn on_unmask(self: *@This()) void {
        const latched = Epr.ctr_rx | Epr.setup;
        if (self.epr[0] & latched == latched and self.stat(.tx) == .stall and self.stat(.rx) == .stall)
            self.unmasked_stall_over_setup += 1;
    }

    fn stat(self: *const @This(), dir: enum { rx, tx }) Stat {
        return switch (dir) {
            .rx => @fromBackingInt(@intCast(@as(u2, @truncate(self.epr[0] >> 12)))),
            .tx => @fromBackingInt(@intCast(@as(u2, @truncate(self.epr[0] >> 4)))),
        };
    }

    /// The host takes the armed IN of `ep`: STAT_TX VALID→NAK, DTOG_TX toggled, CTR_TX
    /// set (RM v2.5 §21.2.2 (2)).
    fn complete_in(self: *@This(), ep: u4) void {
        const epr = &self.epr[ep];
        if (stat_of(epr.*, .tx) != .valid) return;
        const tx_addr = self.pma[Btable.tx_addr_offset(ep) / 2];
        const len = self.pma[Btable.tx_count_offset(ep) / 2] & 0x3FF;
        if (self.ins_len < self.ins.len) {
            self.ins[self.ins_len] = .{
                .ep = ep,
                .len = len,
                .first = if (len == 0) null else @truncate(self.pma[tx_addr / 2]),
            };
            self.ins_len += 1;
        }
        epr.* = ((epr.* & ~Epr.stat_tx_mask) | (@as(u16, @backingInt(Stat.nak)) << 4) | Epr.ctr_tx) ^ Epr.dtog_tx;
    }

    /// The host sends `bytes` to `ep`, accepted only at STAT_RX VALID: STAT_RX
    /// VALID→NAK, DTOG_RX toggled, CTR_RX set (§21.2.2 (3)). The SETUP bit follows the
    /// reception only while CTR_RX is clear (§21.3.6).
    fn complete_out(self: *@This(), ep: u4, bytes: []const u8) void {
        const epr = &self.epr[ep];
        if (stat_of(epr.*, .rx) != .valid) return;
        if (ep == 0) self.write_ep0_packet(bytes) else {
            const rx_addr = self.pma[Btable.rx_addr_offset(ep) / 2];
            const rx_count = &self.pma[Btable.rx_count_offset(ep) / 2];
            var i: usize = 0;
            while (i < bytes.len) : (i += 2) {
                const hi: u16 = if (i + 1 < bytes.len) bytes[i + 1] else 0;
                self.pma[rx_addr / 2 + i / 2] = bytes[i] | (hi << 8);
            }
            rx_count.* = (rx_count.* & ~@as(u16, 0x3FF)) | @as(u16, @intCast(bytes.len));
        }
        const setup_bit: u16 = if (epr.* & Epr.ctr_rx != 0) Epr.setup else 0;
        epr.* = ((epr.* & ~(Epr.stat_rx_mask | (Epr.setup & ~setup_bit))) | (@as(u16, @backingInt(Stat.nak)) << 12) | Epr.ctr_rx) ^ Epr.dtog_rx;
    }

    fn deliver(self: *@This(), event: TestEvent) void {
        self.deliver_event(event);
        self.poke();
    }

    fn deliver_event(self: *@This(), event: TestEvent) void {
        const ep0 = &self.epr[0];
        const rx_addr = self.pma[Btable.rx_addr_offset(0) / 2];
        const rx_count = &self.pma[Btable.rx_count_offset(0) / 2];
        switch (event) {
            .setup => |bytes| {
                if (self.stat(.rx) == .disabled) {
                    self.ignored_setups += 1;
                    return;
                }
                const over_held = ep0.* & Epr.ctr_rx != 0 and switch (self.setup_over_held_out_form) {
                    .bytes => ep0.* & Epr.setup == 0,
                    .setup => true,
                };
                if (self.setup_over_held_out and over_held) {
                    self.setups_over_held_out += 1;
                    if (!self.setup_over_held_out_acked) self.discarded_setups += 1;
                    for (0..4) |i| self.pma[rx_addr / 2 + i] = std.mem.readInt(u16, bytes[2 * i ..][0..2], .little);
                    rx_count.* = (rx_count.* & ~@as(u16, 0x3FF)) | 8;
                    if (self.setup_over_held_out_form == .setup) {
                        const nak = @as(u16, @backingInt(Stat.nak));
                        ep0.* = (ep0.* & ~(Epr.stat_tx_mask | Epr.stat_rx_mask)) | (nak << 4) | (nak << 12) |
                            Epr.dtog_tx | Epr.dtog_rx;
                    }
                    return;
                }
                // `accept_setup_over` models a part that takes a SETUP over a held CTR_RX
                // (H14), whatever EP0's type.
                const over = ep0.* & Epr.ctr_rx != 0 and switch (self.accept_setup_over) {
                    .nothing => false,
                    .out => ep0.* & Epr.setup == 0,
                    .anything => true,
                };
                if (ep0.* & Epr.ctr_rx != 0 and !over) {
                    self.discarded_setups += 1;
                    return;
                }
                if (!over and ep0.* & Epr.ep_type_mask == 0) {
                    self.bulk_ignored_setups += 1;
                    return;
                }
                self.merges = 0;
                for (0..4) |i| self.pma[rx_addr / 2 + i] = std.mem.readInt(u16, bytes[2 * i ..][0..2], .little);
                rx_count.* = (rx_count.* & ~@as(u16, 0x3FF)) | 8;
                const nak = @as(u16, @backingInt(Stat.nak));
                ep0.* = (ep0.* & Epr.rw_mask) | (ep0.* & Epr.ctr_tx) | Epr.ctr_rx | Epr.setup |
                    (nak << 4) | (nak << 12) | Epr.dtog_tx | Epr.dtog_rx;
            },
            .in_done => self.complete_in(0),
            .ep_in_done => |ep| self.complete_in(ep),
            .out_pid => |out| self.offer_out(out.pid, out.bytes),
            .out_done => |bytes| self.offer_out(@intFromBool(ep0.* & Epr.dtog_rx != 0), bytes),
            .out_partial => |out| {
                self.write_pma_bytes(rx_addr, out.bytes);
                if (out.err) self.flags |= ISTR_ERR;
            },
            .out_inflight => |bytes| {
                self.write_ep0_packet(bytes);
                if (ep0.* & Epr.ctr_rx != 0) {
                    ep0.* ^= Epr.dtog_rx;
                } else ep0.* = ((ep0.* & ~Epr.setup) | Epr.ctr_rx) ^ Epr.dtog_rx;
            },
            .ep_out_done => |out| self.complete_out(out.ep, out.bytes),
        }
    }

    fn port_set(self: *@This(), enable: bool) void {
        self.attached = enable;
        if (!enable) {
            self.detaches += 1;
            if (self.detach_sets_reset) {
                self.flags |= ISTR_RST;
                if (self.reset_clears_regs) {
                    self.epr = @splat(0);
                    self.DADDR.raw = 0;
                }
            }
            return;
        }
        self.flags_at_attach = self.flags;
        self.ctr_at_attach = false;
        for (self.epr) |epr| self.ctr_at_attach = self.ctr_at_attach or epr & (Epr.ctr_rx | Epr.ctr_tx) != 0;
    }
} = .{};

/// A fresh register model, interrupt line, gate and HAL timer.
fn pd_reset_model() void {
    test_usb = .{};
    gate = .{};
    test_watch_clock = .{};
    irq_share.testing.reset();
    irq_share.testing.cs_hooks = .{ .enter = pd_cs_enter, .leave = pd_cs_leave, .depth = pd_cs_depth };
    irq_share.testing.after_dispatch = pd_after_dispatch;
}

fn pd_cs_enter() void {
    test_usb.cs_depth += 1;
}

fn pd_cs_leave() void {
    test_usb.cs_depth -= 1;
    if (test_usb.cs_depth == 0) irq_share.testing.run_pending();
}

fn pd_cs_depth() u32 {
    return test_usb.cs_depth;
}

/// A level-sensitive request stays raised while CTRM and ISTR CTR are set.
fn pd_after_dispatch() void {
    if (test_usb.irq_edge or test_usb.CNTR.read().CTRM == 0 or test_usb.ctr_bits() == 0) return;
    irq_share.testing.pending[@backingInt(irq_share.Line.usb_lp_can1_rx0)] = true;
}

/// The host model of HAL time behind the watch: the counter advances by one tick, one
/// microsecond, each time it is read, however fast the loop reading it turns.
var test_watch_clock: struct {
    running: bool = true,
    ticks: u64 = 0,
    reads: u64 = 0,
    /// Runs just before the `nth` read of the counter (counted from the arming).
    on_read: ?TestAccessHook = null,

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
        @TypeOf(test_usb).run_hook(&self.on_read);
        self.reads += 1;
        const now = self.ticks;
        self.ticks += 1;
        return now;
    }

    /// As `time.tick_deadline_after`: the interval in whole ticks, plus one.
    fn tick_deadline_after_us(self: *@This(), us: u64) Deadline {
        return .{ .start = self.get_ticks(), .budget = us + 1 };
    }
} = .{};

const test_get_descriptor = [8]u8{ 0x80, 6, 0, 1, 0, 0, 18, 0 };
const test_get_long_descriptor = [8]u8{ 0x80, 6, 0, 2, 0, 0, 255, 0 };
const test_set_address = [8]u8{ 0, 5, 9, 0, 0, 0, 0, 0 };
const test_set_line_coding = [8]u8{ 0x21, 0x20, 0, 0, 0, 0, 7, 0 };

/// Runs `init` against a fresh register model.
fn pma_test_device(comptime Device: type) Device {
    pd_reset_model();
    var dev: Device = undefined;
    dev.control = .{};
    dev.init();
    test_usb.detaches = 0;
    return dev;
}

/// Records what the HAL hands the controller for EP0.
const TestPmaController = struct {
    request: enum { reply, ack, listen, refuse } = .reply,
    requests: [4][8]u8 = undefined,
    setups: usize = 0,
    status_in: usize = 0,
    buffers: usize = 0,
    written: ?types.PacketLength = null,
    ctr_rx_at_setup: bool = false,
    tx_at_setup: Stat = .disabled,
    /// The byte every reply chunk is filled with.
    reply_byte: u8 = 0xA1,
    /// Each completed reply chunk is followed by another, as for a long descriptor.
    chunks: bool = false,
    /// Delivered by the SIE while the next request is dispatched.
    during_setup: ?TestEvent = null,
    /// Delivered just after the first EPR read of the next chunk's `ep_writev`.
    during_next_chunk: ?TestEvent = null,
    /// The length of that chunk: 0 for a terminating ZLP.
    next_chunk_len: usize = 64,
    /// Delivered by the SIE, then run, after the request's answer.
    after_events: []const TestEvent = &.{},
    after_answer: ?*const fn () void = null,

    pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, packet: *const types.SetupPacket) void {
        self.requests[self.setups] = @bitCast(packet.*);
        self.setups += 1;
        self.ctr_rx_at_setup = test_usb.epr[0] & Epr.ctr_rx != 0;
        self.tx_at_setup = test_usb.stat(.tx);
        if (self.during_setup) |event| {
            self.during_setup = null;
            test_usb.deliver(event);
        }
        switch (self.request) {
            .reply => self.written = itf.ep_writev(.ep0, &.{&@as([64]u8, @splat(self.reply_byte))}),
            .ack => self.written = itf.ep_writev(.ep0, &.{""}),
            .listen => itf.ep_listen(.ep0, 64),
            .refuse => {},
        }
        for (self.after_events) |event| test_usb.deliver(event);
        if (self.after_answer) |hook| hook();
    }

    pub fn on_ep0_status_in(self: *@This(), _: *usb.DeviceInterface) void {
        self.status_in += 1;
    }

    pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
        self.buffers += 1;
        if (ep.num != .ep0 or ep.dir != .in) return;
        if (self.chunks) self.written = itf.ep_writev(.ep0, &.{&@as([64]u8, @splat(0xB2))});
        if (self.during_next_chunk) |event| {
            self.during_next_chunk = null;
            test_usb.after_read = .{ .reads = 1, .event = event };
            const chunk: [64]u8 = @splat(0xB2);
            self.written = itf.ep_writev(.ep0, &.{chunk[0..self.next_chunk_len]});
        }
    }

    pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
};

test "USBD init and bus reset leave both EP0 directions at NAK" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    test_usb.flags = ISTR_RST;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(0, test_usb.flags);
}

test "USBD holds a SETUP's CTR_RX through its dispatch" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{ .during_setup = .{ .setup = test_set_address } };
    test_usb.deliver(.{ .setup = test_get_descriptor });
    dev.poll(false, &ctl);
    try std.testing.expect(ctl.ctr_rx_at_setup);
    // The SETUP sent during the callback is discarded unacknowledged; the host retries it.
    try std.testing.expectEqual(1, test_usb.discarded_setups);
    try std.testing.expectEqualSlices([8]u8, &.{test_get_descriptor}, ctl.requests[0..ctl.setups]);
    try std.testing.expectEqual(@as(?types.PacketLength, 64), ctl.written);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
}

test "USBD status IN commits the address once and leaves EP0 OUT closed" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{ .request = .ack };
    test_usb.deliver(.{ .setup = test_set_address });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    try std.testing.expectEqual(0, ctl.buffers);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
}

const test_set_configuration = [8]u8{ 0, 9, 1, 0, 0, 0, 0, 0 };
/// SET_REPORT(Output) with a 72-byte report: one full packet and one of 8 bytes.
const test_set_report_72 = [8]u8{ 0x21, 0x09, 0, 2, 0, 0, 72, 0 };
const test_line_coding = [7]u8{ 0x80, 0x25, 0, 0, 0, 0, 8 };
const test_report_72: [72]u8 = blk: {
    var bytes: [72]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 7 + 1);
    break :blk bytes;
};

/// The PMA byte offset of EP0's shared slot.
fn pd_ep0_slot() u16 {
    return test_usb.pma[Btable.rx_addr_offset(0) / 2];
}

fn pd_dtog(dir: PdDir) u1 {
    return @intFromBool(test_usb.epr[0] & (if (dir == .rx) Epr.dtog_rx else Epr.dtog_tx) != 0);
}

/// EP0 as a hook saw it inside a callback.
const PdHoldSeen = struct { ctr_rx: bool, rx: Stat, tx: Stat };
var pd_hold_seen: ?PdHoldSeen = null;

fn pd_record_hold() void {
    pd_hold_seen = .{ .ctr_rx = test_usb.epr[0] & Epr.ctr_rx != 0, .rx = test_usb.stat(.rx), .tx = test_usb.stat(.tx) };
}

fn pd_flip_dtog_tx() void {
    test_usb.epr[0] ^= Epr.dtog_tx;
}

fn pd_latch_reset_flag() void {
    test_usb.flags |= ISTR_RST;
}

/// A control write's SETUP through `poll`, which must leave its first data listen armed.
fn pd_write_setup(dev: anytype, ctl: *usb_detach.testing.Writer, setup: [8]u8) !void {
    test_usb.deliver(.{ .setup = setup });
    dev.poll(false, ctl);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    try std.testing.expectEqual(1, pd_dtog(.rx));
}

test "USBD delivers a control write's data packet once after a clean post-copy check" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .after_answer = pd_record_hold };
    try pd_write_setup(&dev, &ctl, test_set_line_coding);

    pd_hold_seen = null;
    test_usb.deliver(.{ .out_done = &test_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &test_line_coding, ctl.data[0..ctl.len]);
    // The release cleared CTR_RX alone, and the status IN was armed after it.
    try std.testing.expectEqual(PdHoldSeen{ .ctr_rx = false, .rx = .nak, .tx = .valid }, pd_hold_seen.?);
    try std.testing.expectEqual(0, test_usb.epr[0] & (Epr.ctr_rx | Epr.ctr_tx));
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));

    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    try std.testing.expectEqual(1, ctl.packets);
}

fn pd_rewrite_slot() void {
    test_usb.pma[pd_ep0_slot() / 2] ^= 0x5a5a;
}

fn expect_refusal_on_changed_capture(change: *const fn () void) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try pd_write_setup(&dev, &ctl, test_set_line_coding);

    test_usb.deliver(.{ .out_done = &test_line_coding });
    // After the copy's last halfword: a packet still arriving, whose bytes reach the slot
    // before its completion toggles DTOG_RX (G4).
    test_usb.on_pma_read = .{ .offset = pd_ep0_slot() + 6, .action = change };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expectEqual(0, test_usb.detaches);
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
    try std.testing.expectEqual(0, ctl.status_in);
}

test "USBD refuses a data packet when the slot changes during a held data capture" {
    try expect_refusal_on_changed_capture(pd_rewrite_slot);
}

test "USBD retires a data capture when a reset latches during the copy" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.deliver(.{ .out_done = test_report_72[0..64] });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));

    test_usb.deliver(.{ .out_done = test_report_72[64..] });
    test_usb.on_pma_read = .{ .offset = pd_ep0_slot(), .action = pd_latch_reset_flag };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(0, ctl.resets);

    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(0, ctl.status_in);
    try std.testing.expectEqual(0, test_usb.epr[0] & (Epr.ctr_rx | Epr.ctr_tx));
}

test "USBD delivers a multi-packet control write packet by packet" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 }, .after_answer = pd_record_hold };
    try pd_write_setup(&dev, &ctl, test_set_report_72);

    pd_hold_seen = null;
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    // The second listen waits for the first packet's release.
    try std.testing.expectEqual(PdHoldSeen{ .ctr_rx = true, .rx = .nak, .tx = .nak }, pd_hold_seen.?);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    try std.testing.expectEqual(0, pd_dtog(.rx));

    test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &test_report_72, ctl.data[0..ctl.len]);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
}

fn expect_setup_stalled_across_rx_arm(comptime arm: enum { data, status }) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var writer: usb_detach.testing.Writer = .{};
    var reader: TestPmaController = .{};
    test_usb.before_valid = .{ .dir = .rx, .event = .{ .setup = test_set_address } };
    switch (arm) {
        .data => {
            test_usb.deliver(.{ .setup = test_set_line_coding });
            dev.poll(false, &writer);
        },
        .status => {
            test_usb.deliver(.{ .setup = test_get_descriptor });
            dev.poll(false, &reader);
        },
    }
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expect(!dev.ep0_owned);
    try std.testing.expectEqual(Epr.ctr_rx | Epr.setup, test_usb.epr[0] & (Epr.ctr_rx | Epr.setup));

    // The arm can have reopened VALID after the SETUP: that SETUP is answered with
    // STALL, never dispatched.
    switch (arm) {
        .data => dev.poll(false, &writer),
        .status => dev.poll(false, &reader),
    }
    try std.testing.expectEqual(1, writer.setups + reader.setups);
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
}

test "USBD STALLs a SETUP latched across an EP0 RX arm" {
    try expect_setup_stalled_across_rx_arm(.data);
    try expect_setup_stalled_across_rx_arm(.status);
}

test "USBD STALLs a data packet longer than its listen" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 8 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.deliver(.{ .out_done = test_report_72[0..64] });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));

    test_usb.deliver(.{ .out_done = test_report_72[63..] });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
}

test "USBD control-write status IN sets DTOG_TX to DATA1" {
    const Device = Polled(.{}, .{});
    // A single-packet write whose DTOG_TX reads DATA0 before its status, and a control
    // that reads DATA1 there.
    for ([_]?*const fn () void{ pd_flip_dtog_tx, null }) |flip| {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .after_read = flip };
        try pd_write_setup(&dev, &ctl, test_set_line_coding);
        test_usb.deliver(.{ .out_done = &test_line_coding });
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.packets);
        try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
        try std.testing.expectEqual(1, pd_dtog(.tx));
    }
    // A no-data request whose DTOG_TX reads DATA0 after its SETUP, contrary to the
    // DATA1 that SETUP reception forces (RM v2.2 §21.2.2).
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .during_setup = pd_flip_dtog_tx };
    test_usb.deliver(.{ .setup = test_set_configuration });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    try std.testing.expectEqual(1, pd_dtog(.tx));
}

/// A request in EP0's slot with its SETUP latched, as the SIE leaves it.
fn pd_latch_setup_raw(bytes: [8]u8) void {
    test_usb.deliver(.{ .setup = bytes });
}

fn pd_latch_set_address() void {
    pd_latch_setup_raw(test_set_address);
}

test "USBD reset branch clears a SETUP's CTR_RX that the bus reset left latched" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    // The register model keeps EPR0 across the reset: the pre-reset SETUP's CTR_RX
    // and SETUP bits stay set, and ISTR shows CTR beside RESET.
    pd_latch_setup_raw(test_set_line_coding);
    test_usb.flags |= ISTR_RST;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(0, ctl.setups);
    try std.testing.expectEqual(0, test_usb.epr[0] & (Epr.ctr_rx | Epr.ctr_tx));

    // A SETUP latched after the reset branch is served.
    ctl.during_reset = pd_latch_set_address;
    test_usb.flags |= ISTR_RST;
    dev.poll(false, &ctl);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.resets);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_address}, ctl.requests[0..ctl.setups]);
}

test "USBD reset branch clears a data endpoint's CTR_RX that the bus reset left latched" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep2), 64));
    dev.interface.ep_listen(.ep2, 64);
    try std.testing.expectEqual(Stat.valid, pd_stat(2, .rx));
    // The host's packet completed before the reset, and the model keeps the EPR.
    test_usb.epr[2] |= Epr.ctr_rx;
    test_usb.flags |= ISTR_RST;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.buffers);
    try std.testing.expectEqual(0, test_usb.epr[2] & (Epr.ctr_rx | Epr.ctr_tx));
    try std.testing.expectEqual(Stat.disabled, pd_stat(2, .rx));
    try std.testing.expectEqual(Stat.disabled, pd_stat(2, .tx));
}

test "USBD discards a SETUP whose CTR_RX the bus reset cleared" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .during_reset = pd_latch_set_address };
    // The other reading of RM v2.2 §21.3.2: the reset clears the endpoint registers.
    pd_latch_setup_raw(test_set_line_coding);
    test_usb.epr = @splat(0);
    test_usb.flags |= ISTR_RST;
    dev.poll(false, &ctl);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_address}, ctl.requests[0..ctl.setups]);
}

test "USBD refuses EP0 publication outside an owned transfer" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    try std.testing.expectEqual(0, Device.ep_writev(&dev.interface, .ep0, &.{"stale"}));
    Device.ep_listen(&dev.interface, .ep0, 64);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
}

test "USBD re-enumerates when a status OUT clear swallows a SETUP" {
    // The move's clear swallows the SETUP: the service's when the status OUT is delivered,
    // and the poll's late move with the service held off. The record carries the lost
    // SETUP, and the next poll re-enumerates.
    for ([_]bool{ false, true }) |held| {
        const Device = Polled(.{}, .{});
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.buffers);

        irq_share.testing.held = held;
        test_usb.accept_setup_over = .out;
        test_usb.before_rx_clear = .{ .setup = test_set_address };
        test_usb.deliver(.{ .out_done = "" });
        if (held) {
            try std.testing.expect(test_usb.before_rx_clear != null);
            try std.testing.expect(!pending_has(.rx, 0));
        } else {
            try std.testing.expect(test_usb.before_rx_clear == null);
            try std.testing.expect(pending_has(.rx, 0));
            try std.testing.expect(gate.moved_lost_setup);
        }
        const late = gate.late_gates;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.before_rx_clear == null);
        try std.testing.expectEqual(late + @intFromBool(held), gate.late_gates);
        try std.testing.expectEqual(1, test_usb.detaches);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expect(!gate.moved_lost_setup);
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
        irq_share.testing.release();
    }
}

test "USBD re-enumerates when a data packet's release clear swallows a SETUP" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64, 64 } };
    try pd_write_setup(&dev, &ctl, .{ 0x21, 0x09, 0, 2, 0, 0, 192, 0 });
    test_usb.deliver(.{ .out_done = test_report_72[0..64] });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());

    // SETUP B is accepted over the second packet's held CTR_RX just before the release
    // clear, which erases B's latch: TX stays at the NAK the hold published.
    test_usb.deliver(.{ .out_done = test_report_72[0..64] });
    test_usb.accept_setup_over = .out;
    test_usb.before_rx_clear = .{ .setup = test_set_line_coding };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, test_usb.discarded_setups);
    try std.testing.expectEqual(2, ctl.packets);
    try std.testing.expectEqual(1, test_usb.detaches);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));

    // B's data stage is not taken as the abandoned write's third packet.
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = &test_line_coding } });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.packets);
    try std.testing.expectEqual(0, ctl.status_in);
}

test "USBD re-enumerates when a STALLed data packet's release clear swallows a SETUP" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 8 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.deliver(.{ .out_done = test_report_72[0..64] });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());

    // A packet longer than its listen is STALLed under the hold. SETUP B is accepted
    // between the STALL's EPR read and its write, so the STALL overwrites B's forced
    // NAK and the release clear then erases B's latch.
    test_usb.deliver(.{ .out_done = test_report_72[63..] });
    test_usb.accept_setup_over = .out;
    test_usb.after_read = .{ .reads = 2, .event = .{ .setup = test_set_address } };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.after_read == null);
    try std.testing.expectEqual(0, test_usb.discarded_setups);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(1, test_usb.detaches);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
}

test "USBD drops a SETUP that a later reply chunk may have overwritten" {
    const Device = Polled(.{}, .{});
    // A later reply chunk, and a terminating ZLP, armed outside the hold; SETUP B latches
    // after `ep0_current`'s read and the service gates it before the arm.
    for ([_]usize{ 64, 0 }) |chunk| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .next_chunk_len = chunk };
        test_usb.deliver(.{ .setup = test_get_long_descriptor });
        dev.poll(false, &ctl);
        ctl.during_next_chunk = .{ .setup = test_set_address };
        test_usb.deliver(.in_done);
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
        // The arm outside a hold leaves the gate (rule 4): it wrote EP_TYPE BULK, and B
        // stays latched and gated.
        const arm = pd_first_tx_valid(logged) orelse return error.TestExpectedArm;
        try std.testing.expectEqual(0, arm.value & Epr.ep_type_mask);
        try std.testing.expectEqual(Gate.gated, arm.gate);
        try pd_expect_setup_gated(0);
        try std.testing.expectEqual(chunk != 0, dev.discard_setup);
        try std.testing.expect(!dev.ep0_owned);

        // The next poll reaches `handle_setup` from the gated SETUP row.
        ctl.request = .ack;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try pd_expect_open();
        if (chunk != 0) {
            // The chunk shared B's slot: B is dropped with STALL, and nothing is written.
            try std.testing.expectEqual(1, ctl.setups);
            try pd_expect_stalled();
        } else {
            try std.testing.expectEqualSlices([8]u8, &.{ test_get_long_descriptor, test_set_address }, ctl.requests[0..ctl.setups]);
        }
        dev.poll(false, &ctl);
        try std.testing.expectEqual(@as(usize, if (chunk != 0) 1 else 2), ctl.setups);
        try std.testing.expectEqual(0, test_usb.detaches);
        try std.testing.expect(dev.detached == null);
    }
}

test "USBD PMA overrun retires the owned EP0 transfer before a co-latched completion" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    test_usb.deliver(.{ .setup = test_get_long_descriptor });
    dev.poll(false, &ctl);
    test_usb.deliver(.in_done);
    test_usb.flags |= ISTR_PMAOVR;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.buffers);
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
}

fn pd_latch_pmaovr() void {
    test_usb.flags |= ISTR_PMAOVR;
}

test "USBD refuses an EP0 SETUP at the intake when PMAOVR is set before the first reads" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.deliver(.{ .setup = test_set_line_coding });
    // After the reads of `poll` and `handle_ctr`: the intake's read is the first to see it.
    test_usb.on_istr_read = .{ .nth = 2, .action = pd_latch_pmaovr };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.on_istr_read == null);
    try std.testing.expectEqual(0, ctl.setups);
    try pd_expect_stalled();
    // Refused before sample 1: the watch never started.
    try std.testing.expectEqual(0, test_watch_clock.reads);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, test_usb.flags & ISTR_PMAOVR);
    try expect_open_and_receiving(&dev);
}

test "USBD refuses an EP0 SETUP when PMAOVR is set during the watch" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.deliver(.{ .setup = test_set_line_coding });
    // Before the watch's second iteration.
    test_watch_clock.on_read = .{ .nth = 3, .action = pd_latch_pmaovr };
    dev.poll(false, &ctl);
    try std.testing.expect(test_watch_clock.on_read == null);
    try std.testing.expectEqual(0, ctl.setups);
    try pd_expect_stalled();
    dev.poll(false, &ctl);
    try expect_open_and_receiving(&dev);
}

test "USBD refuses an EP0 SETUP at the pre-release check when PMAOVR is set during its dispatch" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .during_setup = pd_latch_pmaovr };
    test_usb.deliver(.{ .setup = test_set_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.setups);
    // STALL from the release itself, not from a later poll's PMAOVR branch.
    try pd_expect_stalled();
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    test_usb.deliver(.{ .out_done = &test_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.packets);
    try expect_open_and_receiving(&dev);
}

test "USBD clearing one CTR flag keeps the other" {
    pd_reset_model();
    const both = Epr.ctr_rx | Epr.ctr_tx;
    test_usb.epr[0] = both;
    Epr.clear_ctr_tx(0);
    try std.testing.expectEqual(Epr.ctr_rx, test_usb.epr[0] & both);
    test_usb.epr[0] = both;
    Epr.clear_ctr_rx(0);
    try std.testing.expectEqual(Epr.ctr_tx, test_usb.epr[0] & both);
}

test "USBD fits two CDC functions and an interrupt IN in the packet memory" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    // Each CDC: an 8-byte notification IN and 64-byte bulk OUT and IN. EP0 keeps its
    // single shared 64-byte slot behind the 64-byte BTABLE.
    const opens = [_]struct { ep: types.Endpoint, size: u16, kind: types.TransferType }{
        .{ .ep = .in(.ep1), .size = 8, .kind = .Interrupt },
        .{ .ep = .out(.ep2), .size = 64, .kind = .Bulk },
        .{ .ep = .in(.ep2), .size = 64, .kind = .Bulk },
        .{ .ep = .in(.ep3), .size = 8, .kind = .Interrupt },
        .{ .ep = .out(.ep4), .size = 64, .kind = .Bulk },
        .{ .ep = .in(.ep4), .size = 64, .kind = .Bulk },
        .{ .ep = .in(.ep5), .size = 64, .kind = .Interrupt },
    };
    for (opens) |o| dev.interface.ep_open(&.{
        .endpoint = o.ep,
        .max_packet_size = .from(o.size),
        .attributes = .{ .transfer_type = o.kind, .usage = .data },
        .interval = 1,
    });
    try std.testing.expectEqual(464, dev.pma_next);
    try std.testing.expect(dev.pma_next <= resources.pma_limit());
}

/// One SETUP through `poll`, with nothing after it.
fn pd_setup_only(dev: anytype, probe: anytype, packet: types.SetupPacket) void {
    test_usb.deliver(.{ .setup = @bitCast(packet) });
    dev.poll(false, probe);
}

/// One SETUP through `poll`, and its status IN if the request was answered.
fn pd_setup(dev: anytype, probe: anytype, packet: types.SetupPacket) void {
    pd_setup_only(dev, probe, packet);
    if (test_usb.stat(.tx) != .valid) return;
    test_usb.deliver(.in_done);
    dev.poll(false, probe);
}

/// A bus reset and SET_CONFIGURATION(1) through `poll`.
fn pd_enumerate(dev: anytype, probe: anytype) void {
    test_usb.flags |= ISTR_RST;
    dev.poll(false, probe);
    pd_setup(dev, probe, usb_detach.testing.set_configuration(1));
}

const PdDir = enum { rx, tx };

fn stat_of(epr: u16, dir: PdDir) Stat {
    const shift: u4 = if (dir == .rx) 12 else 4;
    return @fromBackingInt(@as(u2, @truncate(epr >> shift)));
}

fn pd_stat(ep: u4, dir: PdDir) Stat {
    return stat_of(test_usb.epr[ep], dir);
}

/// The host sends `data` to the armed OUT of `ep`; the SIE NAKs further OUTs and
/// latches CTR_RX (RM v2.5 §21.3.6).
fn pd_out(ep: u4, data: []const u8) !void {
    try std.testing.expectEqual(Stat.valid, pd_stat(ep, .rx));
    const rx_addr = test_usb.pma[Btable.rx_addr_offset(ep) / 2];
    var i: usize = 0;
    while (i < data.len) : (i += 2) {
        const hi: u16 = if (i + 1 < data.len) data[i + 1] else 0;
        test_usb.pma[rx_addr / 2 + i / 2] = data[i] | (hi << 8);
    }
    const count = &test_usb.pma[Btable.rx_count_offset(ep) / 2];
    count.* = (count.* & ~@as(u16, 0x3FF)) | @as(u16, @intCast(data.len));
    const epr = &test_usb.epr[ep];
    epr.* = ((epr.* & ~Epr.stat_rx_mask) | (@as(u16, @backingInt(Stat.nak)) << 12) | Epr.ctr_rx) ^ Epr.dtog_rx;
}

/// The host takes the armed IN of `ep`.
fn pd_in_done(ep: u4) !void {
    try std.testing.expectEqual(Stat.valid, pd_stat(ep, .tx));
    const epr = &test_usb.epr[ep];
    epr.* = ((epr.* & ~Epr.stat_tx_mask) | (@as(u16, @backingInt(Stat.nak)) << 4) | Epr.ctr_tx) ^ Epr.dtog_tx;
}

/// The register model when the controller callback that detached returned.
var pd_sentinel: @TypeOf(test_usb) = undefined;

/// Latches every ISTR flag and fills the EPRs, PMA, DADDR and BTABLE with a pattern,
/// and records the model: from here until the fresh init the stopped controller must
/// not read or write any of it.
fn pd_sentinel_arm() void {
    test_usb.flags = 0x7F00;
    @memset(&test_usb.epr, 0xA5A5);
    @memset(&test_usb.pma, 0xA5A5);
    test_usb.DADDR.raw = 0xA5A5;
    test_usb.BTABLE.raw = 0xA5A5;
    pd_sentinel = test_usb;
}

fn pd_sentinel_check() !void {
    try std.testing.expectEqualDeep(pd_sentinel, test_usb);
}

test "USBD DTR fall with OUT and IN data pending detaches, holds the bus and reattaches fresh" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var probe: t.Probe = .{};
    pd_enumerate(&dev, &probe);
    pd_setup(&dev, &probe, t.line_state(true));
    try std.testing.expectEqual(t.Phase.open, probe.serial().?.session().phase);

    const out_ep = probe.bulk().out;
    const in_ep = probe.bulk().in;
    // The host sent OUT data nobody read, and IN data is armed that the host never took.
    try pd_out(out_ep, "old out");
    dev.poll(false, &probe);
    try std.testing.expectEqual(6, probe.serial().?.write("old in"));
    try std.testing.expect(probe.serial().?.flush());
    try std.testing.expectEqual(Stat.valid, pd_stat(in_ep, .tx));

    usb_detach.test_now_us = 1000;
    probe.after_setup = pd_sentinel_arm;
    const setups = probe.setups;
    const buffers = probe.buffers;
    const resets = probe.resets;
    pd_setup_only(&dev, &probe, t.line_state(false));
    probe.after_setup = null;
    try std.testing.expectEqual(setups + 1, probe.setups);
    try pd_sentinel_check();

    // The function is held in forced reset with every interrupt masked (RM v2.5
    // §21.3.1) and the pull-up removed, and EP0 had no reply or STALL armed.
    try std.testing.expectEqual(TestCntr{ .FRES = 1 }, test_usb.CNTR.read());
    try std.testing.expect(!test_usb.attached);
    try std.testing.expectEqual(1, test_usb.detaches);
    try std.testing.expectEqual(Stat.nak, stat_of(test_usb.epr0_at_fres, .tx));
    try std.testing.expectEqual(Stat.nak, stat_of(test_usb.epr0_at_fres, .rx));
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expect(probe.serial() == null);

    // The pull-up stays off for at least the PMA minimum, and nothing is touched meanwhile.
    usb_detach.test_now_us = 1000 + usb_detach.pma_hold_us;
    dev.poll(false, &probe);
    try pd_sentinel_check();

    // The latches left from before the stop are consumed by the fresh init before the
    // pull-up is enabled, and none is dispatched.
    test_usb.flags = ISTR_RST | ISTR_SUSP;
    usb_detach.test_now_us += 1;
    dev.poll(false, &probe);
    try std.testing.expect(test_usb.attached);
    try std.testing.expectEqual(0, test_usb.flags_at_attach);
    try std.testing.expect(!test_usb.ctr_at_attach);
    try std.testing.expectEqual(0, test_usb.flags);
    try std.testing.expectEqual(TestCntr{ .CTRM = 1 }, test_usb.CNTR.read());
    try std.testing.expectEqual(buffers, probe.buffers);
    try std.testing.expectEqual(setups + 1, probe.setups);
    try std.testing.expectEqual(resets, probe.resets);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(dev.interface.retire_by_detach);
    try std.testing.expect(!dev.ep0_owned);

    // The next enumeration carries no old byte in either direction.
    pd_enumerate(&dev, &probe);
    const serial = probe.serial().?;
    try std.testing.expectEqual(t.Phase.initial, serial.session().phase);
    try std.testing.expect(serial.session().tx_idle);
    pd_setup(&dev, &probe, t.line_state(true));
    try std.testing.expect(dev.interface.live());
    try std.testing.expectEqual(t.Phase.open, serial.session().phase);
    try pd_out(out_ep, "new");
    dev.poll(false, &probe);
    var rx: [64]u8 = undefined;
    var n = serial.read(&rx);
    n += serial.read(rx[n..]);
    try std.testing.expectEqualStrings("new", rx[0..n]);
    try std.testing.expectEqual(5, serial.write("fresh"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(Stat.valid, pd_stat(in_ep, .tx));
    try std.testing.expectEqual(5, Btable.get_tx_count(in_ep));
    var tx: [5]u8 = undefined;
    Pma.read_bytes(test_usb.pma[Btable.tx_addr_offset(in_ep) / 2], &tx, tx.len);
    try std.testing.expectEqualStrings("fresh", &tx);
    try std.testing.expectEqual(0, test_usb.epr[in_ep] & Epr.dtog_tx);
}

fn pd_latch_reset() void {
    test_usb.flags |= ISTR_RST;
}

test "USBD reset latched during a completion callback exits the poll and is consumed first" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var probe: t.Probe = .{};
    pd_enumerate(&dev, &probe);
    pd_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    // A full packet leaves its terminating ZLP to the completion callback.
    try std.testing.expectEqual(64, serial.write(&@as([64]u8, @splat('x'))));
    try pd_in_done(in_ep);
    test_usb.flags |= ISTR_SUSP;
    probe.before_buffer = pd_latch_reset;
    dev.poll(false, &probe);
    probe.before_buffer = null;
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
    // The ZLP was not armed and the poll wrote no interrupt flag after the callback.
    try std.testing.expectEqual(Stat.nak, pd_stat(in_ep, .tx));
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);
    try std.testing.expectEqual(ISTR_RST | ISTR_SUSP, test_usb.flags);

    const buffers = probe.buffers;
    const resets = probe.resets;
    dev.poll(false, &probe);
    try std.testing.expectEqual(resets + 1, probe.resets);
    try std.testing.expectEqual(buffers, probe.buffers);
    try std.testing.expectEqual(0, test_usb.flags);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(probe.serial() == null);
}

/// Echoes each OUT packet on the IN of the same endpoint number, as an application may,
/// after the host's reset has been latched.
const PdEchoController = struct {
    buffers: usize = 0,
    written: ?types.PacketLength = null,

    pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const types.SetupPacket) void {}

    pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
        self.buffers += 1;
        if (ep.dir != .out) return;
        test_usb.flags |= ISTR_RST;
        self.written = itf.ep_writev(ep.num, &.{"echo"});
    }

    pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
};

/// Submits IN data from a request after the host's reset has been latched, as a class
/// driver may.
const PdSubmitInSetupController = struct {
    setups: usize = 0,
    written: ?types.PacketLength = null,

    pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, _: *const types.SetupPacket) void {
        self.setups += 1;
        test_usb.flags |= ISTR_RST;
        self.written = itf.ep_writev(.ep1, &.{"notify"});
    }

    pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: types.Endpoint) void {}

    pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
};

test "USBD SETUP revoked by a reset releases its hold without a STALL or a tail" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    dev.interface.ep_open(&.{
        .endpoint = .in(.ep1),
        .max_packet_size = .from(64),
        .attributes = .{ .transfer_type = .Bulk, .usage = .data },
        .interval = 0,
    });
    var ctl: PdSubmitInSetupController = .{};
    test_usb.deliver(.{ .setup = test_set_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try std.testing.expect(dev.hold == .none);
    try std.testing.expectEqual(ISTR_RST, test_usb.flags);

    // The reset is taken first and the request is not dispatched again.
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, test_usb.flags);
    try std.testing.expectEqual(1, ctl.setups);
}

test "USBD OUT completion that revokes skips the IN completion latched in the same EPR" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    for ([_]types.Endpoint{ .out(.ep1), .in(.ep1) }) |e| dev.interface.ep_open(&.{
        .endpoint = e,
        .max_packet_size = .from(64),
        .attributes = .{ .transfer_type = .Bulk, .usage = .data },
        .interval = 0,
    });
    dev.interface.ep_listen(.ep1, 64);
    try std.testing.expectEqual(3, dev.interface.ep_writev(.ep1, &.{"abc"}));
    try pd_in_done(1);
    try pd_out(1, "o");

    var ctl: PdEchoController = .{};
    dev.poll(false, &ctl);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
    // Only the OUT was dispatched; the IN completion stays latched, and so does the reset.
    try std.testing.expectEqual(1, ctl.buffers);
    try std.testing.expect(test_usb.epr[1] & Epr.ctr_tx != 0);
    try std.testing.expectEqual(ISTR_RST, test_usb.flags);
}

test "USBD refusal on an open idle data IN endpoint stops the function before returning" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var probe: t.Probe = .{};
    pd_enumerate(&dev, &probe);
    pd_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    // A HAL that still marks the endpoint busy while the class submits to it idle.
    dev.st(@fromBackingInt(in_ep), .in).tx_busy = true;
    usb_detach.test_now_us = 1000;
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
    try std.testing.expectEqual(TestCntr{ .FRES = 1 }, test_usb.CNTR.read());
    try std.testing.expect(!test_usb.attached);

    // After the hold the old configuration is retired in core before the pull-up returns.
    const resets = probe.resets;
    usb_detach.test_now_us = 1000 + usb_detach.pma_hold_us + 1;
    dev.poll(false, &probe);
    try std.testing.expectEqual(resets + 1, probe.resets);
    try std.testing.expect(probe.serial() == null);
    try std.testing.expect(test_usb.attached);
    try std.testing.expect(dev.interface.live());
    pd_enumerate(&dev, &probe);
    try std.testing.expectEqual(t.Phase.initial, probe.serial().?.session().phase);
}

test "USBD data submission that finds a reset latched revokes the configuration without arming" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var probe: t.Probe = .{};
    pd_enumerate(&dev, &probe);
    pd_setup(&dev, &probe, t.line_state(true));
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;

    pd_latch_reset();
    Btable.set_tx_count(in_ep, 0x3FF);
    try std.testing.expectEqual(3, serial.write("old"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(Stat.nak, pd_stat(in_ep, .tx));
    try std.testing.expectEqual(0x3FF, Btable.get_tx_count(in_ep));
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);

    dev.poll(false, &probe);
    try std.testing.expect(dev.interface.live());
    try std.testing.expect(probe.serial() == null);
}

// --- Status writes against the SIE ("WCH PMA endpoint status writes" in
// docs/design/usb-device.md) ---

/// Whether every logged write of `ep` from log entry `from` ran with interrupts masked.
fn sw_masked_from(from: usize, ep: u4) bool {
    for (test_usb.stat_log[from..test_usb.stat_log_len]) |entry| {
        if (entry.ep == ep and !entry.masked) return false;
    }
    return true;
}

/// Index of the first logged write of `ep` from `from` that left `dir` VALID.
fn sw_first_valid(from: usize, ep: u4, dir: PdDir) ?usize {
    for (test_usb.stat_log[from..test_usb.stat_log_len], from..) |entry, i| {
        if (entry.ep == ep and (if (dir == .tx) entry.tx else entry.rx) == .valid) return i;
    }
    return null;
}

/// A control read A whose first chunk (A's marker 0xA1) and status OUT are armed after
/// the release.
fn sw_control_read(dev: anytype, ctl: *TestPmaController) !void {
    test_usb.deliver(.{ .setup = test_get_long_descriptor });
    dev.poll(false, ctl);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    try std.testing.expect(dev.ep0_owned);
}

test "USBD settle reaches its target whatever the SIE moved in the window" {
    const nak: u16 = @backingInt(Stat.nak);
    const valid: u16 = @backingInt(Stat.valid);
    for ([_]u4{ 0, 2 }) |ep| {
        const ep_type: EP_Type = if (ep == 0) .control else .bulk;
        const base: u16 = @as(u16, ep) | (@as(u16, @backingInt(ep_type)) << 9);
        for ([_]Stat{ .nak, .stall, .disabled }) |target| {
            for ([_]PdDir{ .tx, .rx }) |dir| {
                const completion: TestEvent = switch (dir) {
                    .tx => if (ep == 0) .in_done else .{ .ep_in_done = ep },
                    .rx => if (ep == 0) .{ .out_done = "" } else .{ .ep_out_done = .{ .ep = ep, .bytes = "" } },
                };
                const events = [_]?TestEvent{ completion, null, .{ .setup = test_set_address } };
                // A SETUP is received on a control endpoint only.
                const count: usize = if (ep == 0) 3 else 2;
                for (events[0..count]) |event| {
                    pd_reset_model();
                    const shift: u4 = if (dir == .tx) 4 else 12;
                    const other: u4 = if (dir == .tx) 12 else 4;
                    test_usb.epr[ep] = base | (valid << shift) | (nak << other);
                    if (event) |e| test_usb.before_stat_write = .{ .ep = ep, .event = e };
                    const settled = switch (dir) {
                        .tx => Epr.settle(ep, target, null),
                        .rx => Epr.settle(ep, null, target),
                    };
                    try std.testing.expectEqual(target, pd_stat(ep, dir));
                    try std.testing.expectEqual(Stat.nak, pd_stat(ep, if (dir == .tx) .rx else .tx));
                    try std.testing.expect(test_usb.before_stat_write == null);
                    try std.testing.expect(test_usb.epr_reads <= 2);
                    try std.testing.expect(test_usb.epr_writes <= 2);
                    try std.testing.expect(sw_masked_from(0, ep));
                    try std.testing.expectEqual(0, test_usb.cs_depth);
                    const moved = if (dir == .tx) settled.moved_tx else settled.moved_rx;
                    if (event) |e| {
                        try std.testing.expect(moved);
                        const ctr = if (e == .in_done or e == .ep_in_done) Epr.ctr_tx else Epr.ctr_rx;
                        try std.testing.expect(test_usb.epr[ep] & ctr != 0);
                    } else {
                        try std.testing.expect(!moved);
                        try std.testing.expectEqual(1, test_usb.epr_writes);
                    }
                }
            }
        }
    }
}

test "USBD stall_control outside a hold keeps EP0 open to the next SETUP" {
    const Device = Polled(.{}, .{});
    for ([_]TestEvent{ .in_done, .{ .out_done = "" } }) |event| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        try sw_control_read(&dev, &ctl);
        test_usb.flags |= ISTR_PMAOVR;
        test_usb.before_stat_write = .{ .ep = 0, .event = event };
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.before_stat_write == null);
        try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
        try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
        // The completion latched in the window is taken, and drops nothing.
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, test_usb.epr[0] & (Epr.ctr_rx | Epr.ctr_tx));

        test_usb.deliver(.{ .setup = test_set_address });
        try std.testing.expectEqual(0, test_usb.ignored_setups);
        ctl.request = .ack;
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{ test_get_long_descriptor, test_set_address }, ctl.requests[0..ctl.setups]);
    }
}

test "USBD stall_control under a hold keeps TX at STALL when a TX left VALID completes" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    // The state `handle_setup` dispatches a request in: its SETUP's CTR_RX held.
    test_usb.deliver(.{ .setup = test_get_descriptor });
    const packet: types.SetupPacket = @bitCast(test_get_descriptor);
    dev.control.setup(&packet);
    dev.ep0_owned = true;
    dev.hold = .setup;
    // The fake leaves TX VALID itself: no port path arms an IN under a hold.
    test_usb.epr[0] = (test_usb.epr[0] & ~Epr.stat_tx_mask) | (@as(u16, @backingInt(Stat.valid)) << 4);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    test_usb.before_stat_write = .{ .ep = 0, .event = .in_done };
    dev.stall_control(.held);
    try std.testing.expect(test_usb.before_stat_write == null);
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
}

test "USBD stall_control outside a hold leaves a SETUP in its window to the next poll" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    try sw_control_read(&dev, &ctl);
    test_usb.flags |= ISTR_PMAOVR;
    test_usb.before_stat_write = .{ .ep = 0, .event = .{ .setup = test_set_address } };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_stat_write == null);
    try std.testing.expect(!dev.ep0_owned);
    // B's data or status stage gets NAK, not A's STALL, until B is dispatched.
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Epr.ctr_rx | Epr.setup, test_usb.epr[0] & (Epr.ctr_rx | Epr.setup));
    test_usb.deliver(.in_done);
    try std.testing.expectEqual(0, test_usb.ins_len);

    ctl.request = .ack;
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{ test_get_long_descriptor, test_set_address }, ctl.requests[0..ctl.setups]);
}

test "USBD stall_control outside a hold withdraws its STALL before unmasking over a SETUP" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    try sw_control_read(&dev, &ctl);
    test_usb.flags |= ISTR_PMAOVR;
    // B lands between the settle's first read and its first write, so the settle's
    // correction writes A's STALL over B's forced NAK.
    test_usb.before_stat_write = .{ .ep = 0, .event = .{ .setup = test_set_address } };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_stat_write == null);
    // A USB interrupt pending since the settle is taken at the first unmask: by then
    // B's fields must be back at NAK.
    try std.testing.expectEqual(0, test_usb.unmasked_stall_over_setup);
    try std.testing.expectEqual(0, test_usb.cs_depth);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Epr.ctr_rx | Epr.setup, test_usb.epr[0] & (Epr.ctr_rx | Epr.setup));
}

test "USBD retire_ep0 does not re-arm A's reply for a SETUP in its window" {
    const Device = Polled(.{}, .{});
    {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        try sw_control_read(&dev, &ctl);
        test_usb.before_stat_write = .{ .ep = 0, .event = .{ .setup = test_get_descriptor } };
        dev.retire_ep0();
        try std.testing.expect(test_usb.before_stat_write == null);
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
        // B's first IN token comes before the poll serves B.
        test_usb.deliver(.in_done);
        ctl.reply_byte = 0xB7;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(2, ctl.setups);
        test_usb.deliver(.in_done);
        try std.testing.expectEqual(1, test_usb.ins_len);
        try std.testing.expectEqual(@as(?u8, 0xB7), test_usb.ins[0].first);
    }
    {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        try sw_control_read(&dev, &ctl);
        test_usb.before_stat_write = .{ .ep = 0, .event = .in_done };
        dev.retire_ep0();
        try std.testing.expect(test_usb.before_stat_write == null);
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
        test_usb.deliver(.in_done);
        try std.testing.expectEqual(1, test_usb.ins_len);
    }
}

test "USBD handle_out0 does not re-arm a leftover chunk for the next SETUP" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    try sw_control_read(&dev, &ctl);
    // The host ends the data stage early with its status OUT, which the service moves;
    // SETUP B arrives during the withdrawal of A's chunk, made on the record.
    test_usb.deliver(.{ .out_done = "" });
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try std.testing.expect(pending_has(.rx, 0));
    test_usb.before_stat_write = .{ .ep = 0, .event = .{ .setup = test_get_descriptor } };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_stat_write == null);
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expectEqual(Epr.ctr_rx | Epr.setup, test_usb.epr[0] & (Epr.ctr_rx | Epr.setup));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    test_usb.deliver(.in_done);
    ctl.reply_byte = 0xB7;
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{ test_get_long_descriptor, test_get_descriptor }, ctl.requests[0..ctl.setups]);
    test_usb.deliver(.in_done);
    try std.testing.expectEqual(1, test_usb.ins_len);
    try std.testing.expectEqual(@as(?u8, 0xB7), test_usb.ins[0].first);
}

test "USBD publish_rx withdrawal stays at NAK when an OUT completes in its window" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var writer: usb_detach.testing.Writer = .{};
    test_usb.before_valid = .{ .dir = .rx, .event = .{ .setup = test_set_address } };
    // The data listen's arm is the first STAT write of the poll; the withdrawal the second.
    test_usb.before_stat_write = .{ .ep = 0, .event = .{ .out_done = "x" }, .skip = 1 };
    test_usb.deliver(.{ .setup = test_set_line_coding });
    const logged = test_usb.stat_log_len;
    dev.poll(false, &writer);
    try std.testing.expect(test_usb.before_valid == null);
    try std.testing.expect(test_usb.before_stat_write == null);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    // The arm, its check and the withdrawal run in one critical section.
    try std.testing.expect(sw_masked_from(sw_first_valid(logged, 0, .rx).?, 0));

    // B is answered with STALL, and no further OUT is accepted.
    dev.poll(false, &writer);
    try std.testing.expectEqual(1, writer.setups);
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
    test_usb.deliver(.{ .out_done = "y" });
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
}

test "USBD ep_writev withdrawal stays at NAK when an IN completes in its window" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{ .chunks = true };
    test_usb.deliver(.{ .setup = test_get_long_descriptor });
    dev.poll(false, &ctl);
    test_usb.deliver(.in_done);
    // SETUP B latches across the next chunk's arm, and B's first IN token completes
    // during the withdrawal.
    test_usb.before_valid = .{ .dir = .tx, .event = .{ .setup = test_set_address } };
    test_usb.before_stat_write = .{ .ep = 0, .event = .in_done, .skip = 1 };
    const logged = test_usb.stat_log_len;
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_valid == null);
    try std.testing.expect(test_usb.before_stat_write == null);
    try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expect(sw_masked_from(sw_first_valid(logged, 0, .tx).?, 0));
    try std.testing.expectEqual(2, test_usb.ins_len);
    test_usb.deliver(.in_done);
    try std.testing.expectEqual(2, test_usb.ins_len);
}

test "USBD handle_setup repeated NAK settles a stale TX" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{ .request = .refuse };
    test_usb.deliver(.{ .setup = test_get_descriptor });
    // TX left VALID at the dispatch, and its IN completes in the repeated NAK's window.
    test_usb.epr[0] ^= @as(u16, @backingInt(Stat.nak) ^ @backingInt(Stat.valid)) << 4;
    test_usb.before_stat_write = .{ .ep = 0, .event = .in_done };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_stat_write == null);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(Stat.nak, ctl.tx_at_setup);
}

test "USBD ep_close_all leaves a racing endpoint DISABLED, not STALL" {
    const Device = Polled(.{}, .{});
    for ([_]PdDir{ .tx, .rx }) |raced| {
        var dev = pma_test_device(Device);
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.in(.ep1), 64));
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep2), 64));
        try std.testing.expectEqual(3, dev.interface.ep_writev(.ep1, &.{"abc"}));
        dev.interface.ep_listen(.ep2, 64);
        test_usb.before_stat_write = switch (raced) {
            .tx => .{ .ep = 1, .event = .{ .ep_in_done = 1 } },
            .rx => .{ .ep = 2, .event = .{ .ep_out_done = .{ .ep = 2, .bytes = "o" } } },
        };
        Device.ep_close_all(&dev.interface);
        try std.testing.expect(test_usb.before_stat_write == null);
        for ([_]u4{ 1, 2 }) |ep| {
            try std.testing.expectEqual(Stat.disabled, pd_stat(ep, .tx));
            try std.testing.expectEqual(Stat.disabled, pd_stat(ep, .rx));
            try std.testing.expectEqual(0, test_usb.epr[ep] & (Epr.ctr_rx | Epr.ctr_tx));
        }
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.in(.ep1), 64));
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep2), 64));
        try std.testing.expectEqual(Stat.nak, pd_stat(1, .tx));
        try std.testing.expectEqual(0, test_usb.epr[1] & Epr.dtog_tx);
        try std.testing.expectEqual(Stat.nak, pd_stat(2, .rx));
        try std.testing.expectEqual(0, test_usb.epr[2] & Epr.dtog_rx);
    }
}

test "USBD arms and completion-time NAKs are not raced by the SIE" {
    const Device = Polled(.{}, .{});
    const events = [_]TestEvent{
        .{ .ep_in_done = 2 },
        .{ .ep_out_done = .{ .ep = 2, .bytes = "z" } },
        .{ .setup = test_set_address },
        .in_done,
        .{ .out_done = "" },
    };
    const Site = enum { listen, write, handle_out, handle_in, open, configure };
    for (events) |event| for ([_]bool{ false, true }) |after| for (std.enums.values(Site)) |site| {
        // An arm leaves its field VALID, which a completion after it legitimately moves.
        if (after and (site == .listen or site == .write)) continue;
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        const hook: TestStatHook = .{ .ep = 2, .event = event };
        const install = struct {
            fn install(h: TestStatHook, a: bool) void {
                if (a) test_usb.after_stat_write = h else test_usb.before_stat_write = h;
            }
        }.install;
        if (site == .configure) {
            install(hook, after);
            Epr.configure(2, .bulk, .nak, .nak);
            try std.testing.expectEqual(Stat.nak, pd_stat(2, .tx));
            try std.testing.expectEqual(Stat.nak, pd_stat(2, .rx));
            continue;
        }
        if (site == .open) install(hook, after);
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.in(.ep2), 64));
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep2), 64));
        switch (site) {
            .configure => unreachable,
            .open => {},
            .listen => {
                install(hook, after);
                dev.interface.ep_listen(.ep2, 64);
            },
            .write => {
                install(hook, after);
                try std.testing.expectEqual(1, dev.interface.ep_writev(.ep2, &.{"w"}));
            },
            .handle_out => {
                dev.interface.ep_listen(.ep2, 64);
                try pd_out(2, "o");
                install(hook, after);
                dev.poll(false, &ctl);
                try std.testing.expectEqual(1, ctl.buffers);
            },
            .handle_in => {
                try std.testing.expectEqual(1, dev.interface.ep_writev(.ep2, &.{"w"}));
                try pd_in_done(2);
                install(hook, after);
                dev.poll(false, &ctl);
                try std.testing.expectEqual(1, ctl.buffers);
            },
        }
        try std.testing.expectEqual(if (site == .write) Stat.valid else Stat.nak, pd_stat(2, .tx));
        try std.testing.expectEqual(if (site == .listen) Stat.valid else Stat.nak, pd_stat(2, .rx));
        try std.testing.expectEqual(0, test_usb.arms_over_valid);
    };

    // The assertion trips on an arm over VALID, except on an isochronous endpoint.
    pd_reset_model();
    test_usb.expect_arm_over_valid = true;
    test_usb.epr[2] = 2 | (@as(u16, @backingInt(EP_Type.bulk)) << 9) | (@as(u16, @backingInt(Stat.valid)) << 12);
    Epr.arm(2, .rx, null);
    try std.testing.expectEqual(1, test_usb.arms_over_valid);
    test_usb.epr[3] = 3 | (@as(u16, @backingInt(EP_Type.iso)) << 9) | (@as(u16, @backingInt(Stat.valid)) << 4);
    Epr.arm(3, .tx, null);
    try std.testing.expectEqual(1, test_usb.arms_over_valid);
}

// --- The EP0 gate and its backstop ("Merged-stage host tests" in docs/design/usb-device.md) ---

fn pd_ep0_type() u16 {
    return (test_usb.epr[0] & Epr.ep_type_mask) >> 9;
}

fn pd_expect_gated() !void {
    try std.testing.expectEqual(Gate.gated, gate.ep0);
    try std.testing.expectEqual(@backingInt(EP_Type.bulk), pd_ep0_type());
    try std.testing.expectEqual(0, test_usb.CNTR.read().CTRM);
}

fn pd_expect_open() !void {
    try std.testing.expectEqual(Gate.open, gate.ep0);
    try std.testing.expectEqual(@backingInt(EP_Type.control), pd_ep0_type());
    try std.testing.expectEqual(1, test_usb.CNTR.read().CTRM);
}

fn pd_expect_stalled() !void {
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.stall, test_usb.stat(.tx));
}

fn pd_count0() u16 {
    return test_usb.pma[Btable.rx_count_offset(0) / 2] & 0x3FF;
}

/// The first bytes of EP0's slot.
fn pd_slot(comptime n: usize) [n]u8 {
    var bytes: [n]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(test_usb.pma[(pd_ep0_slot() + i) / 2] >> @intCast(8 * (i % 2)));
    return bytes;
}

/// The first HAL write after log entry `from` that left STAT_TX VALID.
fn pd_first_tx_valid(from: usize) ?TestEpr0Write {
    for (test_usb.epr0_log[from..test_usb.epr0_log_len]) |entry| {
        if (!entry.service and entry.tx == .valid) return entry;
    }
    return null;
}

fn pd_service_writes(from: usize) usize {
    var n: usize = 0;
    for (test_usb.epr0_log[from..test_usb.epr0_log_len]) |entry| n += @intFromBool(entry.service);
    return n;
}

fn pd_service_now() void {
    gate_service();
}

/// The bytes a hook offers as the host's next EP0 OUT, at the PID DTOG_RX expects.
var pd_offer_bytes: []const u8 = &.{};
/// What the gate and CTRM read when the hook ran.
var pd_offer_seen: ?struct { gate: Gate, ctrm: u1 } = null;

fn pd_offer() void {
    pd_offer_seen = .{ .gate = gate.ep0, .ctrm = test_usb.CNTR.read().CTRM };
    test_usb.deliver(.{ .out_done = pd_offer_bytes });
}

fn pd_offer_line_coding() void {
    pd_offer_bytes = &test_line_coding;
    pd_offer();
}

/// The host sends the line coding again with the PID of its first transmission.
fn pd_retransmit_line_coding() void {
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = &test_line_coding } });
}

fn pd_offer_report_tail() void {
    test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
}

/// A next packet whose bytes repeat the slot's first bytes: only DTOG_RX shows it.
fn pd_offer_report_tail_like_head() void {
    test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[0..8] } });
}

fn pd_latch_line_coding_setup() void {
    test_usb.deliver(.{ .setup = test_set_line_coding });
}

fn pd_latch_report_head() void {
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
}

fn pd_raise_line() void {
    irq_share.testing.raise(.usb_lp_can1_rx0);
}

var pd_dispatches_at_write: ?usize = null;

fn pd_record_dispatches() void {
    pd_dispatches_at_write = irq_share.testing.dispatches;
}

test "USBD gate holds a control write's data stage until the release" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.deliver(.{ .setup = test_set_line_coding });
    try pd_expect_gated();
    // The host offers its data stage again and again before the poll comes round: each
    // offer is NAKed, and rewrites COUNT0_RX alone.
    for (0..3) |_| test_usb.deliver(.{ .out_done = &test_line_coding });
    try std.testing.expectEqual(3, test_usb.naks);
    try std.testing.expectEqual(7, pd_count0());
    try std.testing.expectEqual(1, pd_dtog(.rx));
    try std.testing.expectEqualSlices(u8, &test_set_line_coding, &pd_slot(8));
    // One more offer during the SETUP's copy.
    test_usb.on_pma_read = .{ .offset = pd_ep0_slot(), .action = pd_offer_line_coding };
    dev.poll(false, &ctl);
    try std.testing.expectEqual(4, test_usb.naks);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_line_coding}, ctl.requests[0..ctl.setups]);
    try pd_expect_open();
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));

    test_usb.deliver(.{ .out_done = &test_line_coding });
    try pd_expect_gated();
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &test_line_coding, ctl.data[0..ctl.len]);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    try std.testing.expectEqual(1, ctl.packets);
}

test "USBD gate serves a multi-packet control write across slow polls" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    try pd_expect_gated();
    // The second packet waits behind the first one's hold.
    test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
    try std.testing.expectEqual(1, test_usb.naks);
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try pd_expect_open();
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    try std.testing.expectEqual(0, pd_dtog(.rx));

    test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
    try pd_expect_gated();
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &test_report_72, ctl.data[0..ctl.len]);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
}

test "USBD delivers the latch snapshot's length when a NAKed OUT rewrites COUNT0_RX" {
    const Device = Polled(.{}, .{});
    {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
        try pd_write_setup(&dev, &ctl, test_set_report_72);
        test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
        test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
        try std.testing.expectEqual(8, pd_count0());
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
        try std.testing.expectEqualSlices(u8, test_report_72[0..64], ctl.data[0..ctl.len]);
    }
    // A SETUP is taken, not refused on its count.
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.deliver(.{ .setup = test_set_line_coding });
    test_usb.deliver(.{ .out_done = &test_line_coding });
    try std.testing.expectEqual(7, pd_count0());
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_line_coding}, ctl.requests[0..ctl.setups]);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
}

test "USBD control read ends at a status OUT after the release" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    test_usb.deliver(.{ .setup = test_get_descriptor });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.buffers);
    // The service moves the status OUT: CTR_RX clear, EP0 a control endpoint with CTRM
    // set, and the record set.
    test_usb.deliver(.{ .out_done = "" });
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try pd_expect_open();
    try std.testing.expect(pending_has(.rx, 0));
    try std.testing.expect(!gate.moved_lost_setup);
    const logged = test_usb.epr0_log_len;
    dev.poll(false, &ctl);
    // `handle_out0` ended the read from the record, with no STALL and no EPR0 clear.
    for (test_usb.epr0_log[logged..test_usb.epr0_log_len]) |w| try std.testing.expect(w.value & Epr.ctr_rx != 0);
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expect(!dev.ep0_owned);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(0, test_usb.detaches);
    try pd_expect_open();
}

/// Runs `pd_at_reply_arm` just after the HAL write that sets EP0's STAT_TX VALID.
var pd_at_reply_arm: *const fn () void = pd_status_out;

fn pd_wait_reply_arm() void {
    if (test_usb.stat(.tx) != .valid) {
        test_usb.on_epr0_write = .{ .action = pd_wait_reply_arm };
        return;
    }
    pd_at_reply_arm();
}

fn pd_arm_at_reply_arm(action: *const fn () void) void {
    pd_at_reply_arm = action;
    test_usb.on_epr0_write = .{ .action = pd_wait_reply_arm };
}

/// The host takes the reply and sends its status OUT.
fn pd_reply_taken_then_status_out() void {
    test_usb.deliver(.in_done);
    test_usb.deliver(.{ .out_done = "" });
}

/// At `publish_rx`'s `ep0_current` read, the second EPR0 read after the reply's arm (the
/// post-write check's is the first).
fn pd_status_out_before_rx_arm() void {
    test_usb.on_epr_read = .{ .nth = 2, .action = pd_reply_taken_then_status_out };
}

/// EP0 as the hold's release clear left it.
var pd_at_clear: ?struct { tx: Stat, count: u16, slot: [4]u8 } = null;
/// Run after `pd_record_at_clear` has recorded.
var pd_after_clear_then: ?*const fn () void = null;

fn pd_record_at_clear() void {
    if (test_usb.epr[0] & Epr.ctr_rx != 0) {
        test_usb.on_epr0_write = .{ .action = pd_record_at_clear };
        return;
    }
    pd_at_clear = .{
        .tx = test_usb.stat(.tx),
        .count = test_usb.pma[Btable.tx_count_offset(0) / 2] & 0x3FF,
        .slot = pd_slot(4),
    };
    if (pd_after_clear_then) |next| {
        pd_after_clear_then = null;
        next();
    }
}

fn pd_arm_status_out_before_rx_arm() void {
    pd_arm_at_reply_arm(pd_status_out_before_rx_arm);
}

test "USBD keeps a read's hold gated through its reply copy and arms the reply after the release" {
    const Device = Polled(.{}, .{});
    // GET_DESCRIPTOR's reply through `ep_writev`, and an empty reply through `ep_ack`; the
    // status OUT after `publish_rx`'s arm, and before it.
    for ([_]bool{ false, true }) |empty| {
        for ([_]bool{ false, true }) |out_before_arm| {
            var dev = pma_test_device(Device);
            var ctl: TestPmaController = .{ .request = if (empty) .ack else .reply };
            test_usb.deliver(.{ .setup = test_get_descriptor });
            try pd_expect_gated();
            pd_at_clear = null;
            pd_after_clear_then = if (out_before_arm) pd_arm_status_out_before_rx_arm else null;
            test_usb.on_epr0_write = .{ .action = pd_record_at_clear };
            const logged = test_usb.epr0_log_len;
            dev.poll(false, &ctl);
            try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
            // Under the hold: the copy and COUNT0_TX written, STAT_TX at NAK.
            const at_clear = pd_at_clear orelse return error.TestExpectedClear;
            try std.testing.expectEqual(Stat.nak, at_clear.tx);
            try std.testing.expectEqual(@as(u16, if (empty) 0 else 64), at_clear.count);
            if (!empty) try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0xA1)), &at_clear.slot);
            // No write under the hold sets STAT_TX VALID or EP_TYPE CONTROL; the release clear
            // opens the gate; the TX arm follows it, masked, at DATA1; then the status OUT arm.
            const writes = test_usb.epr0_log[logged..test_usb.epr0_log_len];
            var clear: ?usize = null;
            var arm: ?usize = null;
            var rx_arm: ?usize = null;
            for (writes, 0..) |entry, i| {
                if (entry.service) continue;
                if (clear == null) {
                    if (entry.value & Epr.ctr_rx == 0) {
                        clear = i;
                        try std.testing.expectEqual(epr0_control, entry.value & Epr.ep_type_mask);
                        try std.testing.expectEqual(Gate.open, entry.gate);
                    } else {
                        try std.testing.expect(entry.tx != .valid);
                        try std.testing.expectEqual(0, entry.value & Epr.ep_type_mask);
                        try std.testing.expectEqual(Gate.gated, entry.gate);
                    }
                } else if (arm == null) {
                    if (entry.tx == .valid) arm = i;
                } else if (rx_arm == null and entry.value & Epr.stat_rx_mask != 0) rx_arm = i;
            }
            _ = clear orelse return error.TestExpectedClear;
            const tx_arm = writes[arm orelse return error.TestExpectedArm];
            try std.testing.expect(tx_arm.masked);
            try std.testing.expect(tx_arm.ctrm);
            try std.testing.expectEqual(epr0_control, tx_arm.value & Epr.ep_type_mask);
            try std.testing.expectEqual(@as(?types.PacketLength, if (empty) 0 else 64), ctl.written);
            if (out_before_arm) {
                // The status OUT completed before `publish_rx`'s arm, which wrote nothing.
                try std.testing.expectEqual(null, rx_arm);
                try std.testing.expect(pending_has(.rx, 0));
                try std.testing.expectEqual(1, test_usb.ins_len);
            } else {
                _ = rx_arm orelse return error.TestExpectedRxArm;
                try std.testing.expectEqual(1, pd_dtog(.tx));
                try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
                try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
                try std.testing.expect(dev.control.answered);
                pd_reply_taken_then_status_out();
            }
            dev.poll(false, &ctl);
            try std.testing.expectEqual(1, test_usb.ins_len);
            try std.testing.expect(!dev.ep0_owned);
            try std.testing.expect(!pending_has(.rx, 0));
            try pd_expect_not_stalled();
            try std.testing.expectEqual(0, test_usb.detaches);
            try pd_expect_open();
        }
    }
}

/// The cases of "USBD serves or drops a SETUP, and refuses an OUT, that comes between a read's release and its reply".
const PdReplyWindow = enum { setup_before_arm, setup_across_arm, out_before_arm, out_across_arm };

test "USBD serves or drops a SETUP, and refuses an OUT, that comes between a read's release and its reply" {
    const Device = Polled(.{}, .{});
    inline for (comptime std.enums.values(PdReplyWindow)) |case| {
        for ([_]bool{ false, true }) |empty| {
            var dev = pma_test_device(Device);
            var ctl: TestPmaController = .{ .request = if (empty) .ack else .reply };
            test_usb.deliver(.{ .setup = test_get_descriptor });
            switch (case) {
                // After rule 5's read and `after_release`'s, before the arm's section.
                .setup_before_arm, .out_before_arm => {
                    pd_after_clear_nth = 2;
                    pd_after_clear_action = if (case == .setup_before_arm) pd_deliver_set_address else pd_out_status;
                    test_usb.on_epr0_write = .{ .action = pd_arm_after_clear };
                },
                // Between the arm's read and its write.
                .setup_across_arm => test_usb.before_valid = .{ .dir = .tx, .event = .{ .setup = test_set_address } },
                // Between the arm's write and its post-write read.
                .out_across_arm => test_usb.after_stat_write = .{ .ep = 0, .event = .{ .out_done = "" } },
            }
            const logged = test_usb.epr0_log_len;
            dev.poll(false, &ctl);
            try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
            try std.testing.expect(test_usb.before_valid == null and test_usb.after_stat_write == null);
            try std.testing.expectEqual(1, ctl.setups);
            try std.testing.expectEqual(1, pd_hal_rx_clears(logged));
            try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
            try std.testing.expect(!dev.control.answered);
            try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
            try pd_expect_not_stalled();
            try std.testing.expectEqual(0, test_usb.ins_len);
            switch (case) {
                .setup_before_arm, .setup_across_arm => {
                    if (case == .setup_before_arm) try std.testing.expectEqual(null, pd_first_tx_valid(logged));
                    try std.testing.expect(!dev.ep0_owned);
                    const dropped = case == .setup_across_arm and !empty;
                    try std.testing.expectEqual(dropped, dev.discard_setup);
                    try pd_expect_setup_gated(0);
                    ctl.request = .ack;
                    dev.poll(false, &ctl);
                    dev.poll(false, &ctl);
                    if (dropped) {
                        // A non-empty reply was VALID across B's reception: B is dropped with STALL.
                        try std.testing.expectEqual(1, ctl.setups);
                        try pd_expect_stalled();
                    } else {
                        try std.testing.expectEqualSlices([8]u8, &.{ test_get_descriptor, test_set_address }, ctl.requests[0..ctl.setups]);
                        try pd_expect_not_stalled();
                    }
                },
                .out_before_arm, .out_across_arm => {
                    if (case == .out_before_arm) try std.testing.expectEqual(null, pd_first_tx_valid(logged));
                    // The request stays owned with `answered` clear; the poll refuses it from the
                    // record.
                    try std.testing.expect(dev.ep0_owned);
                    try std.testing.expect(pending_has(.rx, 0));
                    dev.poll(false, &ctl);
                    try std.testing.expect(!pending_has(.rx, 0));
                    try std.testing.expect(!dev.ep0_owned);
                    try pd_expect_stalled();
                    ctl.request = .ack;
                    test_usb.deliver(.{ .setup = test_set_address });
                    dev.poll(false, &ctl);
                    try std.testing.expectEqualSlices([8]u8, &.{ test_get_descriptor, test_set_address }, ctl.requests[0..ctl.setups]);
                },
            }
            try std.testing.expectEqual(0, test_usb.detaches);
            try std.testing.expect(dev.detached == null);
        }
    }
}

/// Holds the service off, then delivers a zero-length OUT, which stays latched.
fn pd_hold_then_out_status() void {
    irq_share.testing.held = true;
    test_usb.deliver(.{ .out_done = "" });
}

test "USBD arms nothing when an OUT latches before after_release's read, and the poll refuses the request" {
    const Device = Polled(.{}, .{});
    const Kind = enum { status_in, reply, empty_reply };
    for (std.enums.values(Kind)) |kind| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = if (kind == .reply) .reply else .ack };
        test_usb.deliver(.{ .setup = if (kind == .status_in) test_set_configuration else test_get_descriptor });
        // Just after the release's rule-5 read, before `after_release`'s.
        pd_after_clear_nth = 1;
        pd_after_clear_action = pd_hold_then_out_status;
        test_usb.on_epr0_write = .{ .action = pd_arm_after_clear };
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
        try std.testing.expectEqual(1, ctl.setups);
        // `after_release` saw CTR_RX set with SETUP clear: `ep_writev` returned before its
        // arm, and the latch is left to the poll.
        try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
        try std.testing.expectEqual(null, pd_first_tx_valid(logged));
        try std.testing.expect(dev.ep0_owned);
        try std.testing.expect(!dev.control.answered);
        try std.testing.expect(test_usb.epr[0] & Epr.ctr_rx != 0);
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
        // The poll's late move, then `handle_out0`'s refusal outside a hold.
        dev.poll(false, &ctl);
        try std.testing.expect(!dev.ep0_owned);
        try std.testing.expect(!pending_has(.rx, 0));
        try pd_expect_stalled();
        try std.testing.expectEqual(0, test_usb.detaches);
        try std.testing.expectEqual(0, test_usb.ins_len);
        try std.testing.expectEqual(0, ctl.status_in);
        irq_share.testing.release();
    }
}

/// The EPR0 read after the reply's arm at which `pd_complete_reply` runs.
var pd_complete_nth: u32 = 1;
/// The service is held off, so CTR_TX stays in the register until the poll. Clear, the
/// fake's line runs it at the first point the HAL is unmasked.
var pd_complete_held = false;

fn pd_complete_reply() void {
    if (pd_complete_held) irq_share.testing.held = true;
    test_usb.deliver(.in_done);
}

fn pd_complete_at_nth_read() void {
    test_usb.on_epr_read = .{ .nth = pd_complete_nth, .action = pd_complete_reply };
}

test "USBD does not re-enumerate when a read's reply completes after its arm" {
    const Device = Polled(.{}, .{});
    // At each EPR0 read from the arm's post-write check to `publish_rx`'s: CTR_TX left in
    // the register with the service held off, and moved by the service, which the line
    // runs at the first point the HAL is unmasked (at the end of a masked section for a
    // read inside one).
    for ([_]bool{ true, false }) |held| {
        for (1..5) |nth| {
            var dev = pma_test_device(Device);
            var ctl: TestPmaController = .{};
            pd_complete_nth = @intCast(nth);
            pd_complete_held = held;
            pd_arm_at_reply_arm(pd_complete_at_nth_read);
            test_usb.deliver(.{ .setup = test_get_descriptor });
            dev.poll(false, &ctl);
            try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
            try std.testing.expectEqual(1, test_usb.ins_len);
            try std.testing.expectEqual(0, test_usb.detaches);
            try std.testing.expect(dev.ep0_owned);
            try std.testing.expectEqual(@as(?types.PacketLength, 64), ctl.written);
            try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
            // The status OUT ends the read.
            test_usb.deliver(.{ .out_done = "" });
            dev.poll(false, &ctl);
            dev.poll(false, &ctl);
            try std.testing.expect(!dev.ep0_owned);
            try std.testing.expect(!pending_has(.rx, 0));
            try std.testing.expectEqual(0, gate.tx_pending);
            try pd_expect_not_stalled();
            try std.testing.expectEqual(0, test_usb.detaches);
            try pd_expect_open();
        }
    }
}

/// The cases of "USBD refuses a read whose reply copy changed before its arm or that sees ERR after it".
const PdReplyChange = enum {
    /// A failed packet during the copy, after the pre-release check.
    err_in_copy,
    /// Slot bytes changed after the release, before the arm, with no ERR.
    bytes_after_release,
    /// A failed packet after the release that writes the chunk's own bytes.
    err_same_bytes,
    /// SETUP B over the held SETUP latch after the copy, just before the release clear,
    /// which takes its latch.
    setup_over_hold,
    /// The same with the previous request's reply completion pending.
    setup_over_hold_tx_pending,
    /// ERR set between the arm's write and its post-write read.
    err_after_arm,
};

fn pd_partial_err_in_copy() void {
    test_usb.deliver(.{ .out_partial = .{ .bytes = &.{ 0x11, 0x22, 0x33 }, .err = true } });
}

fn pd_partial_bytes() void {
    test_usb.deliver(.{ .out_partial = .{ .bytes = &.{ 0x11, 0x22, 0x33 } } });
}

const pd_reply_head: [4]u8 = @splat(0xA1);

fn pd_partial_err_same_bytes() void {
    test_usb.deliver(.{ .out_partial = .{ .bytes = &pd_reply_head, .err = true } });
}

fn expect_reply_change_refused(comptime change: PdReplyChange) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    if (change == .setup_over_hold_tx_pending) {
        // The previous read's reply is taken, and the service moves its CTR_TX.
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        test_usb.deliver(.in_done);
        try std.testing.expect(pending_has(.tx, 0));
    }
    test_usb.deliver(.{ .setup = test_get_descriptor });
    switch (change) {
        .err_in_copy => test_usb.on_pma_write = .{ .offset = pd_ep0_slot(), .action = pd_partial_err_in_copy },
        .bytes_after_release, .err_same_bytes => {
            pd_after_clear_nth = 2;
            pd_after_clear_action = if (change == .bytes_after_release) pd_partial_bytes else pd_partial_err_same_bytes;
            test_usb.on_epr0_write = .{ .action = pd_arm_after_clear };
        },
        .setup_over_hold, .setup_over_hold_tx_pending => {
            test_usb.accept_setup_over = .anything;
            test_usb.before_rx_clear = .{ .setup = test_set_address };
        },
        .err_after_arm => test_usb.after_stat_write = .{ .ep = 0, .event = .{ .out_partial = .{ .bytes = "", .err = true } } },
    }
    const setups = ctl.setups;
    const ins = test_usb.ins_len;
    const logged = test_usb.epr0_log_len;
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.on_pma_write == null and test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
    // A change before the arm is caught by the reply check, which ends without an arm.
    if (change != .err_after_arm) try std.testing.expectEqual(null, pd_first_tx_valid(logged));
    try std.testing.expect(test_usb.before_rx_clear == null and test_usb.after_stat_write == null);
    try std.testing.expectEqual(setups + 1, ctl.setups);
    try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
    try std.testing.expect(!dev.control.answered);
    try std.testing.expect(!dev.ep0_owned);
    try pd_expect_stalled();
    try std.testing.expectEqual(ins, test_usb.ins_len);
    try std.testing.expectEqual(0, test_usb.detaches);
    try std.testing.expect(dev.detached == null);
    // A SETUP delivered after the next poll, which clears the ERR a failed packet left
    // with no latch untaken, is dispatched once.
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, test_usb.flags & ISTR_ERR);
    ctl.request = .ack;
    test_usb.deliver(.{ .setup = test_set_address });
    dev.poll(false, &ctl);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(setups + 2, ctl.setups);
    try std.testing.expectEqualSlices(u8, &test_set_address, &ctl.requests[setups + 1]);
    try std.testing.expectEqual(0, test_usb.detaches);
}

test "USBD refuses a read whose reply copy changed before its arm or that sees ERR after it" {
    inline for (comptime std.enums.values(PdReplyChange)) |change| try expect_reply_change_refused(change);
}

/// The hold's CTR_RX-only clear comes first and the status IN's arm after it: gated to
/// open, CTRM set, then a masked TX VALID at DATA1 with count 0.
fn pd_expect_release_then_status_in(logged: usize) !void {
    var clear: ?usize = null;
    for (test_usb.epr0_log[logged..test_usb.epr0_log_len], logged..) |entry, i| {
        if (entry.service or entry.value & Epr.ctr_rx != 0) continue;
        try std.testing.expectEqual(null, clear);
        clear = i;
        try std.testing.expectEqual(epr0_control, entry.value & Epr.ep_type_mask);
        try std.testing.expectEqual(Gate.open, entry.gate);
    }
    const at = clear orelse return error.TestUnexpectedResult;
    // No write under the hold set STAT_TX VALID.
    for (test_usb.epr0_log[logged..at]) |entry| try std.testing.expect(entry.tx != .valid);
    const arm = pd_first_tx_valid(at + 1) orelse return error.TestUnexpectedResult;
    try std.testing.expect(arm.masked);
    try std.testing.expect(arm.ctrm);
    try std.testing.expectEqual(epr0_control, arm.value & Epr.ep_type_mask);
    try std.testing.expectEqual(1, pd_dtog(.tx));
    try std.testing.expectEqual(0, test_usb.pma[Btable.tx_count_offset(0) / 2] & 0x3FF);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
}

/// After the status IN completes, a SETUP is dispatched once, with no re-enumeration and
/// no STALL.
fn pd_expect_next_setup_served(dev: anytype, ctl: anytype) !void {
    test_usb.deliver(.in_done);
    dev.poll(false, ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    const setups = ctl.setups;
    test_usb.deliver(.{ .setup = test_set_address });
    dev.poll(false, ctl);
    try std.testing.expectEqual(setups + 1, ctl.setups);
    try std.testing.expectEqualSlices(u8, &test_set_address, &ctl.requests[setups]);
    try std.testing.expectEqual(0, test_usb.detaches);
    try pd_expect_not_stalled();
}

test "USBD releases a control write's hold before its status IN" {
    const Device = Polled(.{}, .{});
    {
        // SET_CONFIGURATION, under its SETUP's hold.
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .ack };
        test_usb.deliver(.{ .setup = test_set_configuration });
        try pd_expect_gated();
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
        try pd_expect_release_then_status_in(logged);
        try std.testing.expectEqual(1, pd_hal_rx_clears(logged));
        try pd_expect_next_setup_served(&dev, &ctl);
    }
    // SET_LINE_CODING, under its data packet's hold.
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try pd_write_setup(&dev, &ctl, test_set_line_coding);
    test_usb.deliver(.{ .out_done = &test_line_coding });
    try pd_expect_gated();
    const logged = test_usb.epr0_log_len;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.packets);
    try pd_expect_release_then_status_in(logged);
    try std.testing.expectEqual(1, pd_hal_rx_clears(logged));
    try pd_expect_next_setup_served(&dev, &ctl);
}

/// The EPR0 read after the hold's release clear behind which `pd_after_clear_action`
/// runs: the first is rule 5's read, the second `after_release`'s.
var pd_after_clear_nth: u32 = 2;
var pd_after_clear_action: *const fn () void = pd_deliver_set_address;

fn pd_deliver_set_address() void {
    test_usb.deliver(.{ .setup = test_set_address });
}

fn pd_out_status() void {
    test_usb.deliver(.{ .out_done = "" });
}

fn pd_arm_after_clear() void {
    if (test_usb.epr[0] & Epr.ctr_rx != 0) {
        test_usb.on_epr0_write = .{ .action = pd_arm_after_clear };
        return;
    }
    test_usb.on_epr_read = .{ .nth = pd_after_clear_nth, .action = pd_after_clear_action };
}

test "USBD serves a SETUP that latches between the release and the status IN" {
    const Device = Polled(.{}, .{});
    for ([_]bool{ false, true }) |across_arm| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .ack };
        test_usb.deliver(.{ .setup = test_set_configuration });
        if (across_arm) {
            // Between the arm's read and its write: the post-write check withdraws TX.
            test_usb.before_valid = .{ .dir = .tx, .event = .{ .setup = test_set_address } };
        } else {
            // After rule 5's read and `after_release`'s, before the arm's: the arm writes
            // nothing.
            pd_after_clear_nth = 2;
            pd_after_clear_action = pd_deliver_set_address;
            test_usb.on_epr0_write = .{ .action = pd_arm_after_clear };
        }
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
        try std.testing.expect(test_usb.before_valid == null);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expectEqual(1, pd_hal_rx_clears(logged));
        if (!across_arm) try std.testing.expectEqual(null, pd_first_tx_valid(logged));
        try std.testing.expect(!dev.ep0_owned);
        try std.testing.expect(!dev.discard_setup);
        try pd_expect_setup_gated(0);
        try pd_expect_not_stalled();
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
        dev.poll(false, &ctl);
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{ test_set_configuration, test_set_address }, ctl.requests[0..ctl.setups]);
        try std.testing.expectEqual(0, ctl.status_in);
        try std.testing.expectEqual(0, test_usb.detaches);
        try pd_expect_not_stalled();
    }
}

test "USBD ignores a retransmission of the last data packet after the release" {
    const Device = Polled(.{}, .{});
    for ([_]bool{ false, true }) |after_arm| {
        // Sent before the status IN's arm, and after it.
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        try pd_write_setup(&dev, &ctl, test_set_line_coding);
        test_usb.deliver(.{ .out_done = &test_line_coding });
        if (after_arm) {
            ctl.after_answer = pd_retransmit_line_coding;
        } else {
            pd_after_clear_nth = 2;
            pd_after_clear_action = pd_retransmit_line_coding;
            test_usb.on_epr0_write = .{ .action = pd_arm_after_clear };
        }
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
        try std.testing.expectEqual(1, ctl.packets);
        try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.status_in);
        try std.testing.expectEqual(1, ctl.packets);
    }

    // While the hold is gated the retransmission is NAKed, and after the release it does
    // not match the next listen's PID.
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    try std.testing.expectEqual(1, test_usb.naks);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
}

/// The control-write controller, with a bulk OUT on EP1 beside it.
const PdMixController = struct {
    w: usb_detach.testing.Writer = .{},
    ep1_packets: usize = 0,

    pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, setup: *const types.SetupPacket) void {
        self.w.on_setup_req(itf, setup);
    }

    pub fn on_ep0_status_in(self: *@This(), itf: *usb.DeviceInterface) void {
        self.w.on_ep0_status_in(itf);
    }

    pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
        if (comptime ep.num == .ep0) return self.w.on_buffer(itf, ep);
        if (comptime ep.dir == .in) return;
        self.ep1_packets += 1;
        var buf: [64]u8 = undefined;
        _ = itf.ep_readv(ep.num, &.{&buf});
    }

    pub fn on_bus_reset(self: *@This(), itf: *usb.DeviceInterface) void {
        self.w.on_bus_reset(itf);
    }
};

test "USBD gate service moves data-endpoint latches and gates the next SETUP" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: PdMixController = .{};
    dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep1), 64));
    dev.interface.ep_listen(.ep1, 64);
    test_usb.deliver(.{ .ep_out_done = .{ .ep = 1, .bytes = "abc" } });
    try std.testing.expectEqual(0, test_usb.epr[1] & Epr.ctr_rx);
    try std.testing.expectEqual(@as(u32, 1 << 1), gate.rx_pending);
    test_usb.deliver(.{ .setup = test_set_line_coding });
    try pd_expect_gated();
    test_usb.deliver(.{ .out_done = &test_line_coding });
    try std.testing.expectEqual(1, test_usb.naks);

    dev.poll(false, &ctl);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.ep1_packets);
    try std.testing.expectEqual(0, gate.rx_pending);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_line_coding}, ctl.w.requests[0..ctl.w.setups]);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    test_usb.deliver(.{ .out_done = &test_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.w.delivered());
    try std.testing.expectEqual(1, ctl.ep1_packets);
}

var pd_gate_after_first_dispatch: ?Gate = null;
var pd_service_epr0_reads: u32 = 0;

fn pd_record_first_dispatch() void {
    if (pd_gate_after_first_dispatch == null) pd_gate_after_first_dispatch = gate.ep0;
}

fn pd_setup_during_service() void {
    test_usb.on_service_epr_read = null;
    test_usb.deliver(.{ .setup = test_set_line_coding });
}

fn pd_relatch_ep1() void {
    pd_service_epr0_reads += 1;
    test_usb.epr[1] |= Epr.ctr_rx;
}

test "USBD gate service gates a SETUP that latches during its pass, and stops after its last" {
    const Device = Polled(.{}, .{});
    {
        // The SETUP latches after the first pass read EPR0: the next pass gates it within the
        // same dispatch.
        var dev = pma_test_device(Device);
        var ctl: PdMixController = .{};
        dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep1), 64));
        dev.interface.ep_listen(.ep1, 64);
        pd_gate_after_first_dispatch = null;
        irq_share.testing.hook = pd_record_first_dispatch;
        test_usb.on_service_epr_read = pd_setup_during_service;
        test_usb.deliver(.{ .ep_out_done = .{ .ep = 1, .bytes = "abc" } });
        try std.testing.expect(test_usb.on_service_epr_read == null);
        try std.testing.expectEqual(Gate.gated, pd_gate_after_first_dispatch.?);
        try pd_expect_gated();
        dev.poll(false, &ctl);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, late_gate_count());
        try std.testing.expectEqual(1, ctl.ep1_packets);
        try std.testing.expectEqualSlices([8]u8, &.{test_set_line_coding}, ctl.w.requests[0..ctl.w.setups]);
    }
    // A source that latches again at the start of every pass: the service stops after
    // `service_passes`, and what latches after them waits for the next request.
    pd_reset_model();
    gate.endpoints = 2;
    pd_service_epr0_reads = 0;
    test_usb.on_service_epr_read = pd_relatch_ep1;
    gate_service();
    test_usb.on_service_epr_read = null;
    try std.testing.expectEqual(service_passes, pd_service_epr0_reads);
    try std.testing.expect(pending_has(.rx, 1));
}

test "USBD service writes EPR0 only as constants" {
    const both = Epr.ctr_rx | Epr.ctr_tx;
    // A CTR_RX latch listened as a SETUP or as data with `ep0_expect_data`, or unlistened.
    const Kind = enum { setup, data, unlistened };
    const cases = [_]struct { state: Gate, latch: u16, kind: Kind = .data, want: []const u16 }{
        .{ .state = .open, .latch = Epr.ctr_rx, .kind = .setup, .want = &.{epr0_gate} },
        .{ .state = .open, .latch = Epr.ctr_rx, .want = &.{epr0_gate} },
        .{ .state = .open, .latch = Epr.ctr_rx, .kind = .unlistened, .want = &.{epr0_move} },
        .{ .state = .open, .latch = Epr.ctr_tx, .want = &.{epr0_control_move_tx} },
        .{ .state = .open, .latch = both, .kind = .setup, .want = &.{epr0_gate_move_tx} },
        .{ .state = .open, .latch = both, .want = &.{epr0_gate_move_tx} },
        .{ .state = .open, .latch = both, .kind = .unlistened, .want = &.{epr0_move_tx} },
        .{ .state = .gated, .latch = Epr.ctr_rx, .kind = .setup, .want = &.{} },
        .{ .state = .gated, .latch = Epr.ctr_rx, .want = &.{} },
        .{ .state = .gated, .latch = Epr.ctr_rx, .kind = .unlistened, .want = &.{} },
        .{ .state = .gated, .latch = Epr.ctr_tx, .want = &.{epr0_gate_move_tx} },
        .{ .state = .gated, .latch = both, .kind = .setup, .want = &.{epr0_gate_move_tx} },
        .{ .state = .gated, .latch = both, .want = &.{epr0_gate_move_tx} },
        .{ .state = .gated, .latch = both, .kind = .unlistened, .want = &.{epr0_gate_move_tx} },
    };
    const nak: u16 = @backingInt(Stat.nak);
    for (cases) |case| {
        pd_reset_model();
        gate.ep0 = case.state;
        gate.ctrm = case.state == .open;
        gate.expect_data = case.kind == .data;
        const ep_type: u16 = if (case.state == .gated) 0 else epr0_control;
        const setup_bit: u16 = if (case.kind == .setup) Epr.setup else 0;
        test_usb.epr[0] = case.latch | setup_bit | ep_type | (nak << 4) | (nak << 12) | Epr.dtog_rx;
        gate_service();
        var got: [4]u16 = undefined;
        for (test_usb.epr0_log[0..test_usb.epr0_log_len], 0..) |entry, i| {
            try std.testing.expect(entry.service);
            got[i] = entry.value;
        }
        try std.testing.expectEqualSlices(u16, case.want, got[0..test_usb.epr0_log_len]);
        // The toggles stay as the SIE left them, and a listened latch too; an unlistened
        // one with the gate open is moved into the record.
        const moved = case.state == .open and case.kind == .unlistened and case.latch & Epr.ctr_rx != 0;
        try std.testing.expectEqual(if (moved) 0 else case.latch & Epr.ctr_rx, test_usb.epr[0] & Epr.ctr_rx);
        try std.testing.expectEqual(moved, pending_has(.rx, 0));
        try std.testing.expect(!gate.moved_lost_setup);
        try std.testing.expectEqual((nak << 4) | (nak << 12) | Epr.dtog_rx, test_usb.epr[0] & (Epr.stat_tx_mask | Epr.stat_rx_mask | Epr.dtog_tx | Epr.dtog_rx));
        try std.testing.expectEqual(case.latch & Epr.ctr_tx != 0, pending_has(.tx, 0));
        if (moved) {
            try std.testing.expectEqual(Gate.open, gate.ep0);
            try std.testing.expectEqual(@backingInt(EP_Type.control), pd_ep0_type());
            try std.testing.expect(gate.ctrm);
        } else if (case.state == .open and case.latch & Epr.ctr_rx != 0) {
            try std.testing.expectEqual(Gate.gated, gate.ep0);
            try std.testing.expectEqual(@backingInt(EP_Type.bulk), pd_ep0_type());
            try std.testing.expect(!gate.ctrm);
        }
    }
}

fn expect_status_in_through_pending(comptime hook: enum { epr_read, istr_read }) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{ .request = .ack };
    test_usb.deliver(.{ .setup = test_set_address });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    irq_share.testing.held = true;
    test_usb.deliver(.in_done);
    try std.testing.expect(test_usb.epr[0] & Epr.ctr_tx != 0);
    switch (hook) {
        // Between the EPR read and the pending read of `handle_ep0`.
        .epr_read => test_usb.on_epr_read = .{ .action = pd_service_now },
        // Between `handle_ctr`'s ISTR read and its pending read.
        .istr_read => test_usb.on_istr_read = .{ .nth = 2, .action = pd_service_now },
    }
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.on_epr_read == null and test_usb.on_istr_read == null);
    try std.testing.expectEqual(1, ctl.status_in);
    try std.testing.expectEqual(0, gate.tx_pending);
    gate_service();
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    irq_share.testing.release();
}

test "USBD poll reads a latch from the register and the pending set" {
    try expect_status_in_through_pending(.epr_read);
    try expect_status_in_through_pending(.istr_read);

    // A bus reset clears what is pending.
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    gate.tx_pending = 1 | (1 << 2);
    gate.rx_pending = 1 << 2;
    test_usb.flags |= ISTR_RST;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, pending_any());
}

fn expect_open_and_receiving(dev: anytype) !void {
    try pd_expect_open();
    var ctl: TestPmaController = .{ .request = .ack };
    test_usb.deliver(.{ .setup = test_set_address });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_address}, ctl.requests[0..ctl.setups]);
}

test "USBD lifts the gate in every write that clears EP0 CTR_RX" {
    const Device = Polled(.{}, .{});
    {
        // The release after a served request.
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .ack };
        test_usb.deliver(.{ .setup = test_set_configuration });
        try pd_expect_gated();
        dev.poll(false, &ctl);
        try expect_open_and_receiving(&dev);
    }
    {
        // The release after a refusal.
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        test_watch_clock.running = false;
        test_usb.deliver(.{ .setup = test_get_descriptor });
        try pd_expect_gated();
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.setups);
        test_watch_clock.running = true;
        try expect_open_and_receiving(&dev);
    }
    {
        // `retire_ep0` at a reset the first reads see, then `Epr.configure` in the reset
        // branch.
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        test_usb.deliver(.{ .setup = test_get_descriptor });
        try pd_expect_gated();
        test_usb.on_istr_read = .{ .action = pd_latch_reset_flag };
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.setups);
        try std.testing.expectEqual(Gate.gated, gate.ep0);
        dev.poll(false, &ctl);
        try expect_open_and_receiving(&dev);
    }
}

test "USBD release gates a latch that came while CTRM was clear" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    test_usb.irq_edge = true;
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    try pd_expect_gated();
    // The second packet completes between the release write and the setting of CTRM, with
    // RX not yet armed (S3): no interrupt edge follows it.
    test_usb.after_rx_clear = .{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } };
    const dispatches = irq_share.testing.dispatches;
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.after_rx_clear == null);
    try std.testing.expectEqual(dispatches, irq_share.testing.dispatches);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try pd_expect_gated();
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    try std.testing.expectEqual(1, test_usb.naks);
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
}

test "USBD port EPR writes from a read run masked" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: PdMixController = .{};
    ctl.w.listens = &.{ 64, 64 };
    dev.interface.ep_open(&descriptor.Endpoint.bulk(.out(.ep1), 64));
    dev.interface.ep_open(&descriptor.Endpoint.bulk(.in(.ep1), 64));
    dev.interface.ep_listen(.ep1, 64);
    try std.testing.expectEqual(1, dev.interface.ep_writev(.ep1, &.{"w"}));
    test_usb.deliver(.{ .ep_out_done = .{ .ep = 1, .bytes = "abc" } });
    test_usb.deliver(.{ .ep_in_done = 1 });
    dev.poll(false, &ctl);
    try pd_write_setup(&dev, &ctl.w, test_set_report_72);
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    dev.poll(false, &ctl);
    test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
    dev.poll(false, &ctl);
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    var reader: TestPmaController = .{};
    test_usb.deliver(.{ .setup = test_get_descriptor });
    dev.poll(false, &reader);
    test_usb.deliver(.in_done);
    dev.poll(false, &reader);
    test_usb.deliver(.{ .out_done = "" });
    dev.poll(false, &reader);
    try std.testing.expectEqual(1, ctl.ep1_packets);
    try std.testing.expectEqual(1, ctl.w.status_in);
    try std.testing.expectEqual(1, reader.buffers);
    try std.testing.expectEqual(0, test_usb.unmasked_writes);
    for (test_usb.epr0_log[0..test_usb.epr0_log_len]) |entry| {
        if (entry.service) continue;
        try std.testing.expect(entry.masked);
        try std.testing.expectEqual(entry.gate == .gated, entry.value & Epr.ep_type_mask == 0);
    }

    // A request raised between `Epr.arm`'s read and its write waits for the write.
    pd_reset_model();
    irq_share.attach(.usbd, gate_service);
    gate.ep0 = .gated;
    test_usb.epr[0] = Epr.ctr_rx | Epr.setup | (@as(u16, @backingInt(Stat.nak)) << 4);
    test_usb.on_epr_read = .{ .action = pd_raise_line };
    test_usb.on_epr0_write = .{ .action = pd_record_dispatches };
    pd_dispatches_at_write = null;
    Epr.arm(0, .tx, null);
    try std.testing.expectEqual(@as(?usize, 0), pd_dispatches_at_write);
    try std.testing.expectEqual(1, irq_share.testing.dispatches);
    // The arm takes EP_TYPE from the gate (rule 7), and no arm changes the gate.
    try std.testing.expectEqual(Gate.gated, gate.ep0);
    try std.testing.expectEqual(@backingInt(EP_Type.bulk), pd_ep0_type());

    // A request raised at `handle_ep0`'s opening read waits for the section's move.
    var dev3 = pma_test_device(Device);
    var reader3: TestPmaController = .{};
    test_usb.deliver(.{ .setup = test_get_descriptor });
    dev3.poll(false, &reader3);
    test_usb.deliver(.in_done);
    dev3.poll(false, &reader3);
    irq_share.testing.held = true;
    test_usb.deliver(.{ .out_done = "" });
    try std.testing.expect(test_usb.epr[0] & Epr.ctr_rx != 0);
    const before = irq_share.testing.dispatches;
    const logged = test_usb.epr0_log_len;
    test_usb.on_epr_read = .{ .action = pd_unhold_and_raise };
    test_usb.on_epr0_write = .{ .action = pd_record_dispatches };
    pd_dispatches_at_write = null;
    dev3.poll(false, &reader3);
    try std.testing.expectEqual(@as(?usize, before), pd_dispatches_at_write);
    try std.testing.expect(irq_share.testing.dispatches > before);
    const first = test_usb.epr0_log[logged];
    try std.testing.expect(!first.service and first.masked);
    try std.testing.expectEqual(epr0_move, first.value);
}

/// Ends the hold on line 36 and raises it, as a request would at that access.
fn pd_unhold_and_raise() void {
    irq_share.testing.held = false;
    pd_raise_line();
}

test "USBD poll writes the gate when the service did not" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    irq_share.testing.held = true;
    test_usb.deliver(.{ .setup = test_set_line_coding });
    try std.testing.expectEqual(Gate.open, gate.ep0);
    // The data is offered once the first reads have run, during the SETUP's copy.
    pd_offer_seen = null;
    test_usb.on_pma_read = .{ .offset = pd_ep0_slot(), .action = pd_offer_line_coding };
    try std.testing.expectEqual(0, late_gate_count());
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, late_gate_count());
    try std.testing.expectEqual(Gate.gated, pd_offer_seen.?.gate);
    try std.testing.expectEqual(0, pd_offer_seen.?.ctrm);
    try std.testing.expectEqual(1, test_usb.naks);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_line_coding}, ctl.requests[0..ctl.setups]);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    irq_share.testing.release();
    // The service gates the data packet: the count stays, and a fresh start keeps it.
    test_usb.deliver(.{ .out_done = &test_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqual(1, late_gate_count());
    dev.stop();
    dev.start();
    try std.testing.expectEqual(1, late_gate_count());
}

var pd_seen_at_can1: ?Gate = null;

fn pd_can1_service() void {
    pd_seen_at_can1 = gate.ep0;
}

var pd_seen_at_hook: ?Gate = null;

fn pd_dispatch_hook() void {
    pd_seen_at_hook = gate.ep0;
}

test "USBD enables only the transfer interrupt and attaches its service to vector 36" {
    const Device = Polled(.{}, .{});
    const line = @backingInt(irq_share.Line.usb_lp_can1_rx0);
    for ([_]bool{ false, true }) |can1| {
        var dev = pma_test_device(Device);
        if (can1) irq_share.attach(.can1, pd_can1_service);
        irq_share.testing.hook = pd_dispatch_hook;
        pd_seen_at_can1 = null;
        pd_seen_at_hook = null;
        try std.testing.expectEqual(TestCntr{ .CTRM = 1 }, test_usb.CNTR.read());
        try std.testing.expect(irq_share.testing.enabled[line]);
        try std.testing.expectEqual(@as(?irq_share.Service, gate_service), irq_share.service(.usbd));
        // The USBD service ran before CAN1's and the hook.
        test_usb.deliver(.{ .setup = test_get_descriptor });
        try pd_expect_gated();
        try std.testing.expectEqual(if (can1) @as(?Gate, .gated) else null, pd_seen_at_can1);
        try std.testing.expectEqual(@as(?Gate, .gated), pd_seen_at_hook);
        dev.stop();
        try std.testing.expectEqual(can1, irq_share.testing.enabled[line]);
        try std.testing.expectEqual(@as(?irq_share.Service, null), irq_share.service(.usbd));
    }
}

/// CAN1's INTENR as the shared accessor drives it.
const PdIntenr = struct {
    raw: u32 = 0,
    pub fn write_raw(self: *@This(), value: u32) void {
        self.raw = value;
    }
};

test "CAN1 masking leaves the USBD service running" {
    const Device = Polled(.{}, .{});
    const line = @backingInt(irq_share.Line.usb_lp_can1_rx0);
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{ .request = .ack };
    var intenr: PdIntenr = .{};
    irq_share.attach(.can1, pd_can1_service);
    irq_share.can1_intenr.write(&intenr, 0x7F);
    irq_share.can1_intenr.mask(&intenr);
    try std.testing.expectEqual(0, intenr.raw);
    try std.testing.expect(irq_share.testing.enabled[line]);
    pd_seen_at_can1 = null;
    test_usb.deliver(.{ .setup = test_set_address });
    try pd_expect_gated();
    try std.testing.expectEqual(@as(?Gate, null), pd_seen_at_can1);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.setups);
    irq_share.can1_intenr.unmask(&intenr);
    try std.testing.expectEqual(0x7F, intenr.raw);
    test_usb.deliver(.in_done);
    try std.testing.expectEqual(@as(?Gate, .open), pd_seen_at_can1);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.status_in);
    // A detach that ends masked leaves INTENR 0, and line 36 to the USBD service.
    irq_share.can1_intenr.mask(&intenr);
    irq_share.detach(.can1);
    try std.testing.expectEqual(0, intenr.raw);
    try std.testing.expect(irq_share.testing.enabled[line]);
    test_usb.deliver(.{ .setup = test_set_address });
    try pd_expect_gated();
}

test "CAN1 detach keeps a pending USBD request" {
    const Device = Polled(.{}, .{});
    const line = @backingInt(irq_share.Line.usb_lp_can1_rx0);
    _ = pma_test_device(Device);
    irq_share.testing.held = true;
    test_usb.deliver(.{ .setup = test_get_descriptor });
    try std.testing.expect(irq_share.testing.pending[line]);
    irq_share.attach(.can1, pd_can1_service);
    try std.testing.expect(irq_share.testing.pending[line]);
    irq_share.detach(.can1);
    try std.testing.expect(irq_share.testing.pending[line]);
    try std.testing.expectEqual(Gate.open, gate.ep0);
    irq_share.testing.release();
    try pd_expect_gated();
}

test "USBD refuses a SETUP whose slot a data OUT overwrote before the gate" {
    const Device = Polled(.{}, .{});
    const eight = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    for ([_][]const u8{ &test_line_coding, &eight, "" }) |bytes| {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        irq_share.testing.held = true;
        test_usb.deliver(.{ .setup = test_set_line_coding });
        test_usb.deliver(.{ .out_done = bytes });
        try std.testing.expectEqual(1, test_usb.merges);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.setups);
        try pd_expect_stalled();
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        irq_share.testing.release();
        try expect_open_and_receiving(&dev);
    }
}

test "USBD refuses a SETUP whose slot two merged data OUTs overwrote before the gate" {
    const Device = Polled(.{}, .{});
    for ([_][]const u8{ &test_line_coding, "" }) |bytes| {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        irq_share.testing.held = true;
        test_usb.deliver(.{ .setup = test_set_line_coding });
        // Two merges (S5) toggle DTOG_RX back to the SETUP's DATA1 and leave SETUP set:
        // only COUNT0_RX shows that the slot no longer holds the SETUP.
        test_usb.deliver(.{ .out_done = bytes });
        test_usb.deliver(.{ .out_done = bytes });
        try std.testing.expectEqual(2, test_usb.merges);
        try std.testing.expectEqual(1, pd_dtog(.rx));
        try std.testing.expect(test_usb.epr[0] & Epr.setup != 0);
        try std.testing.expectEqual(bytes.len, pd_count0());
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.setups);
        try pd_expect_stalled();
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        irq_share.testing.release();
        try expect_open_and_receiving(&dev);
    }
}

/// The HAL's first EPR0 write after log entry `from` that clears CTR_RX found STAT_TX at
/// STALL: a refusal's STALL is written under the hold, before its release.
fn pd_expect_stall_before_release(from: usize) !void {
    for (test_usb.epr0_log[from..test_usb.epr0_log_len]) |entry| {
        if (entry.service or entry.value & Epr.ctr_rx != 0) continue;
        return std.testing.expectEqual(Stat.stall, entry.tx);
    }
    return error.TestExpectedRelease;
}

test "USBD refuses an EP0 packet whose slot changes after the watch, with STALL before the release" {
    const Device = Polled(.{}, .{});
    {
        // The SETUP's slot changes during its dispatch, with no DTOG_RX toggle.
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .during_setup = pd_rewrite_slot };
        test_usb.deliver(.{ .setup = test_set_line_coding });
        const from = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.setups);
        try pd_expect_stalled();
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try pd_expect_stall_before_release(from);
        test_usb.deliver(.{ .out_done = &test_line_coding });
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.packets);
        try expect_open_and_receiving(&dev);
    }
    {
        // A data packet's slot changes in its callback, after the read.
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .after_read = pd_rewrite_slot };
        try pd_write_setup(&dev, &ctl, test_set_line_coding);
        test_usb.deliver(.{ .out_done = &test_line_coding });
        const from = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.packets);
        try pd_expect_stalled();
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try pd_expect_stall_before_release(from);
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.status_in);
        try expect_open_and_receiving(&dev);
    }
}

/// The bytes the in-flight hooks write.
var pd_inflight_bytes: []const u8 = &.{};

fn pd_inflight_complete() void {
    test_usb.deliver(.{ .out_inflight = pd_inflight_bytes });
}

fn pd_inflight_partial() void {
    test_usb.deliver(.{ .out_partial = .{ .bytes = pd_inflight_bytes[0..@min(3, pd_inflight_bytes.len)] } });
}

const PdLatch = enum { setup, data };

fn expect_inflight_refusal(comptime latch: PdLatch, comptime case: enum { partial_then_complete, partial_during, whole_then_complete }) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    switch (latch) {
        .setup => {
            irq_share.testing.held = true;
            test_usb.deliver(.{ .setup = test_set_report_72 });
            pd_inflight_bytes = &test_line_coding;
        },
        .data => {
            try pd_write_setup(&dev, &ctl, test_set_report_72);
            irq_share.testing.held = true;
            test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
            pd_inflight_bytes = test_report_72[64..];
        },
    }
    const packets = ctl.packets;
    const setups = ctl.setups;
    // Before sample 1, then at the watch's second iteration.
    switch (case) {
        .partial_then_complete => pd_inflight_partial(),
        .partial_during => {},
        .whole_then_complete => test_usb.deliver(.{ .out_partial = .{ .bytes = pd_inflight_bytes } }),
    }
    test_watch_clock.on_read = .{ .nth = 3, .action = switch (case) {
        .partial_during => pd_inflight_partial,
        else => pd_inflight_complete,
    } };
    dev.poll(false, &ctl);
    try std.testing.expect(test_watch_clock.on_read == null);
    try std.testing.expectEqual(packets, ctl.packets);
    try std.testing.expectEqual(setups, ctl.setups);
    try pd_expect_stalled();
    try std.testing.expectEqual(0, test_usb.detaches);
    irq_share.testing.release();
}

test "USBD refuses an EP0 packet when a packet in flight completes during the watch" {
    inline for (.{ PdLatch.setup, PdLatch.data }) |latch| {
        try expect_inflight_refusal(latch, .partial_then_complete);
        try expect_inflight_refusal(latch, .partial_during);
        try expect_inflight_refusal(latch, .whole_then_complete);
    }
}

/// The gate and DTOG_RX when a hook in the intake's copy wrote part of a packet.
var pd_partial_seen: ?struct { gate: Gate, dtog: u1 } = null;

fn pd_partial_in_copy() void {
    pd_inflight_partial();
    pd_partial_seen = .{ .gate = gate.ep0, .dtog = pd_dtog(.rx) };
}

test "USBD refuses an EP0 packet that a data OUT partly overwrites during the copy" {
    // A data OUT writes the first bytes of EP0's slot between the gate and the end of
    // the intake's copy, with DTOG_RX unchanged: inside the copy, after its second slot
    // halfword, with no completion; or before the copy's first slot read, completing at
    // the watch (G4). Under the hold it is refused, never parsed as the SETUP.
    // "refuses an EP0 packet when a packet in flight completes during the watch" covers
    // a partial write before the intake, "refuses a SETUP whose slot a data OUT
    // overwrote before the gate" a whole one before the gate, and "refuses an EP0 packet
    // whose slot changes after the watch" one after the watch.
    const Device = Polled(.{}, .{});
    for ([_]bool{ false, true }) |before_copy| {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        irq_share.testing.held = true;
        test_usb.deliver(.{ .setup = test_set_line_coding });
        pd_inflight_bytes = &test_line_coding;
        pd_partial_seen = null;
        const dtog = pd_dtog(.rx);
        test_usb.on_pma_read = if (before_copy)
            .{ .offset = Btable.rx_addr_offset(0), .action = pd_partial_in_copy }
        else
            .{ .offset = pd_ep0_slot() + 2, .action = pd_partial_in_copy };
        if (before_copy) test_watch_clock.on_read = .{ .nth = 3, .action = pd_inflight_complete };
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_pma_read == null and test_watch_clock.on_read == null);
        const seen = pd_partial_seen orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(Gate.gated, seen.gate);
        try std.testing.expectEqual(dtog, seen.dtog);
        try std.testing.expectEqual(0, ctl.setups);
        try pd_expect_stalled();
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try std.testing.expectEqual(0, test_usb.detaches);
        irq_share.testing.release();
        try expect_open_and_receiving(&dev);
    }
}

test "USBD refuses a request when a data OUT merges through a failed gate" {
    const Device = Polled(.{}, .{});
    for ([_][8]u8{ test_set_line_coding, test_set_report_72 }) |setup| {
        var dev = pma_test_device(Device);
        test_usb.bulk_gate_fails = true;
        pd_offer_bytes = if (setup[6] == 7) &test_line_coding else test_report_72[0..64];
        var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 }, .during_setup = pd_offer };
        test_usb.deliver(.{ .setup = setup });
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expectEqual(0, ctl.packets);
        try pd_expect_stalled();
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.packets);
        try expect_open_and_receiving(&dev);
    }
}

test "USBD refuses a data packet when a packet merges after its copy" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 }, .after_answer = pd_offer_report_tail };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.bulk_gate_fails = true;
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    const from = test_usb.epr0_log_len;
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try pd_expect_stalled();
    try pd_expect_stall_before_release(from);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(0, ctl.status_in);
}

test "USBD refuses a data packet when a packet that repeats its bytes merges after its copy" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 }, .after_answer = pd_offer_report_tail_like_head };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.bulk_gate_fails = true;
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    const from = test_usb.epr0_log_len;
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try pd_expect_stalled();
    try pd_expect_stall_before_release(from);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(0, ctl.status_in);
}

test "USBD leaves a packet completed after the release for the next poll" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.deliver(.{ .setup = test_set_line_coding });
    test_usb.after_rx_clear = .{ .out_done = &test_line_coding };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.after_rx_clear == null);
    try std.testing.expectEqual(1, ctl.setups);
    // No arm: RX stays at NAK, and DTOG_RX at the completion's toggle.
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(0, pd_dtog(.rx));
    try pd_expect_gated();
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.packets);
}

/// The EPR0 read after the release clear that the line coding completes behind. The
/// sweep covers `after_release`'s read, the reads between it and `publish_rx`, and the
/// read the arm is computed from.
var pd_window_nth: u32 = 1;

fn pd_offer_after_clear() void {
    if (test_usb.epr[0] & Epr.ctr_rx != 0) {
        test_usb.on_epr0_write = .{ .action = pd_offer_after_clear };
        return;
    }
    test_usb.on_epr_read = .{ .nth = pd_window_nth, .action = pd_offer_line_coding };
}

test "USBD publish_rx leaves a packet completed behind any read after the release" {
    const Device = Polled(.{}, .{});
    for (1..5) |nth| {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        pd_window_nth = @intCast(nth);
        test_usb.deliver(.{ .setup = test_set_line_coding });
        test_usb.on_epr0_write = .{ .action = pd_offer_after_clear };
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.setups);
        dev.poll(false, &ctl);
        dev.poll(false, &ctl);
        test_usb.on_epr_read = null;
        try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
        try std.testing.expectEqualSlices(u8, &test_line_coding, ctl.data[0..ctl.len]);
        try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    }
}

test "USBD publish_rx withdraws an arm that a packet completes across" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.before_valid = .{ .dir = .rx, .event = .{ .out_done = &test_line_coding } };
    test_usb.deliver(.{ .setup = test_set_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_valid == null);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(0, ctl.packets);
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.packets);
}

/// At the data packet's delivery: COUNT0_RX and the HAL's count-word writes so far.
var pd_intake_count: ?struct { count: u16, writes: usize } = null;

fn pd_record_intake_count() void {
    if (pd_intake_count == null) pd_intake_count = .{ .count = pd_count0(), .writes = test_usb.count0_writes };
}

/// Offers the line coding just after the HAL write that clears the SETUP's CTR_RX.
fn pd_offer_at_clear() void {
    if (test_usb.epr[0] & Epr.ctr_rx != 0) {
        test_usb.on_epr0_write = .{ .action = pd_offer_at_clear };
        return;
    }
    pd_offer_line_coding();
}

test "USBD keeps a control write's data packet that completed before the listen" {
    const Device = Polled(.{}, .{});
    // The data packet completes at NAK just after the release clear, behind each EPR0 read
    // from there to the one `publish_rx`'s arm is computed from (the reads
    // "USBD publish_rx leaves a packet completed behind any read after the release" sweeps),
    // and across the arm, whose post-write check withdraws RX.
    const Placement = union(enum) { at_clear, behind_read: u32, across_arm };
    const placements = [_]Placement{ .at_clear, .{ .behind_read = 1 }, .{ .behind_read = 2 }, .{ .behind_read = 3 }, .{ .behind_read = 4 }, .across_arm };
    for (placements) |at| {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .after_read = pd_record_intake_count };
        pd_intake_count = null;
        switch (at) {
            .at_clear => test_usb.on_epr0_write = .{ .action = pd_offer_at_clear },
            .behind_read => |nth| {
                pd_window_nth = nth;
                test_usb.on_epr0_write = .{ .action = pd_offer_after_clear };
            },
            .across_arm => test_usb.before_valid = .{ .dir = .rx, .event = .{ .out_done = &test_line_coding } },
        }
        test_usb.deliver(.{ .setup = test_set_line_coding });
        const writes = test_usb.count0_writes;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
        try std.testing.expect(test_usb.before_valid == null);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expectEqual(0, ctl.packets);
        try std.testing.expectEqual(Epr.ctr_rx, test_usb.epr[0] & (Epr.ctr_rx | Epr.setup));
        try std.testing.expectEqual(7, pd_count0());
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
        try std.testing.expectEqualSlices(u8, &test_line_coding, ctl.data[0..ctl.len]);
        const intake = pd_intake_count orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(7, intake.count);
        try std.testing.expectEqual(writes, intake.writes);
        // The status IN is armed, nothing STALLed, and the packet is not delivered again.
        try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
        try pd_expect_not_stalled();
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.packets);
        try std.testing.expectEqual(writes, test_usb.count0_writes);
    }
}

test "USBD refuses a control write whose data the release clear consumed" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.bulk_gate_fails = true;
    test_usb.deliver(.{ .setup = test_set_line_coding });
    test_usb.before_rx_clear = .{ .out_done = &test_line_coding };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_rx_clear == null);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try pd_expect_stalled();
    try expect_open_and_receiving(&dev);
}

test "USBD STALLs a no-data request when an OUT merges under its hold" {
    const Device = Polled(.{}, .{});
    const Place = enum { before_ack, before_clear, before_arm };
    for (std.enums.values(Place)) |place| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .ack };
        switch (place) {
            // Merged under the SETUP's hold before `ep_ack`: the pre-release check refuses.
            .before_ack => {
                test_usb.bulk_gate_fails = true;
                ctl.during_setup = .{ .out_done = "" };
            },
            // Merged between the pre-release read and the clear: `after_release` refuses
            // outside the hold.
            .before_clear => {
                test_usb.bulk_gate_fails = true;
                test_usb.before_rx_clear = .{ .out_done = "" };
            },
            // After the release and before the arm: moved, the status IN armed, and the
            // poll refuses the request from the record.
            .before_arm => {
                pd_after_clear_nth = 2;
                pd_after_clear_action = pd_out_status;
                test_usb.on_epr0_write = .{ .action = pd_arm_after_clear };
            },
        }
        test_usb.deliver(.{ .setup = test_set_configuration });
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.before_rx_clear == null);
        try std.testing.expect(test_usb.on_epr0_write == null and test_usb.on_epr_read == null);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expectEqual(0, test_usb.detaches);
        if (place == .before_arm) {
            try std.testing.expect(pending_has(.rx, 0));
            try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
            dev.poll(false, &ctl);
            try std.testing.expect(!pending_has(.rx, 0));
        } else try std.testing.expectEqual(null, pd_first_tx_valid(logged));
        try pd_expect_stalled();
        try std.testing.expect(!dev.ep0_owned);
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.status_in);
        try std.testing.expectEqual(0, test_usb.detaches);
    }
}

test "USBD refuses an EP0 packet when a failed packet wrote the slot" {
    const Device = Polled(.{}, .{});
    {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        irq_share.testing.held = true;
        test_usb.deliver(.{ .setup = test_set_line_coding });
        test_usb.deliver(.{ .out_partial = .{ .bytes = &test_line_coding, .err = true } });
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.setups);
        try pd_expect_stalled();
        irq_share.testing.release();
    }
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    irq_share.testing.held = true;
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    test_usb.deliver(.{ .out_partial = .{ .bytes = test_report_72[64..], .err = true } });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.packets);
    try pd_expect_stalled();
    irq_share.testing.release();
}

test "USBD poll keeps ERR latched while an EP0 latch is untaken" {
    const Device = Polled(.{}, .{});
    {
        // A SETUP latched after the pass's CTR handling.
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        test_usb.flags |= ISTR_ERR;
        test_usb.on_istr_read = .{ .action = pd_latch_line_coding_setup };
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_istr_read == null);
        try std.testing.expect(test_usb.flags & ISTR_ERR != 0);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.setups);
        try pd_expect_stalled();
    }
    {
        // A data packet likewise.
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
        try pd_write_setup(&dev, &ctl, test_set_report_72);
        test_usb.flags |= ISTR_ERR;
        test_usb.on_istr_read = .{ .action = pd_latch_report_head };
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.flags & ISTR_ERR != 0);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.packets);
        try pd_expect_stalled();
    }
    // With no latch, ERR is cleared.
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    test_usb.flags |= ISTR_ERR;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, test_usb.flags & ISTR_ERR);
}

test "USBD refuses an EP0 packet when HAL time is not running" {
    const Device = Polled(.{}, .{});
    {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        test_watch_clock.running = false;
        test_usb.deliver(.{ .setup = test_set_line_coding });
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.setups);
        try pd_expect_stalled();
    }
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try pd_write_setup(&dev, &ctl, test_set_line_coding);
    test_watch_clock.running = false;
    test_usb.deliver(.{ .out_done = &test_line_coding });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, ctl.packets);
    try pd_expect_stalled();
}

test "USBD EP0 watch waits on HAL time" {
    const Device = Polled(.{}, .{});
    // The counter advances only when read: one read for the deadline, then one per
    // iteration until the interval has passed.
    const last_read = pma_ep0_watch_us + 2;
    {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .ack };
        test_usb.deliver(.{ .setup = test_set_address });
        test_watch_clock = .{};
        dev.poll(false, &ctl);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expectEqual(last_read, test_watch_clock.reads);
    }
    {
        // A completion just before the interval has passed.
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .ack };
        test_usb.deliver(.{ .setup = test_set_address });
        pd_inflight_bytes = "";
        test_watch_clock = .{ .on_read = .{ .nth = last_read, .action = pd_inflight_complete } };
        dev.poll(false, &ctl);
        try std.testing.expect(test_watch_clock.on_read == null);
        try std.testing.expectEqual(0, ctl.setups);
        try pd_expect_stalled();
    }
    // One just after it, through a failed gate: the pre-release check refuses it.
    var dev = pma_test_device(Device);
    test_usb.bulk_gate_fails = true;
    pd_offer_bytes = &test_line_coding;
    var ctl: usb_detach.testing.Writer = .{ .during_setup = pd_offer };
    test_usb.deliver(.{ .setup = test_set_line_coding });
    test_watch_clock = .{};
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, ctl.setups);
    try std.testing.expectEqual(last_read, test_watch_clock.reads);
    try pd_expect_stalled();
}

test "USBD refuses a data packet whose DTOG_RX shows a second merged packet" {
    const Device = Polled(.{}, .{});
    {
        // Merged before the latch snapshot.
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
        try pd_write_setup(&dev, &ctl, test_set_report_72);
        test_usb.bulk_gate_fails = true;
        irq_share.testing.held = true;
        test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
        test_usb.deliver(.{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } });
        try std.testing.expectEqual(1, test_usb.merges);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.packets);
        try pd_expect_stalled();
        irq_share.testing.release();
    }
    // Merged during the copy.
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.bulk_gate_fails = true;
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    test_usb.on_pma_read = .{ .offset = pd_ep0_slot() + 2, .action = pd_offer_report_tail };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.on_pma_read == null);
    try std.testing.expectEqual(0, ctl.packets);
    try pd_expect_stalled();
}

test "USBD Epr.arm writes the DTOG_RX toggle only when the read differs" {
    pd_reset_model();
    const nak: u16 = @backingInt(Stat.nak);
    for ([_]u4{ 0, 1 }) |ep| for ([_]u1{ 0, 1 }) |from| for ([_]u1{ 0, 1 }) |to| {
        const ep_type: u16 = if (ep == 0) epr0_control else @as(u16, ep) | (@as(u16, @backingInt(EP_Type.bulk)) << 9);
        test_usb.epr[ep] = ep_type | (nak << 12) | (if (from == 1) Epr.dtog_rx else 0);
        const writes = test_usb.epr_writes;
        Epr.arm(ep, .rx, to);
        try std.testing.expectEqual(writes + 1, test_usb.epr_writes);
        try std.testing.expectEqual(to, @intFromBool(test_usb.epr[ep] & Epr.dtog_rx != 0));
        try std.testing.expectEqual(Stat.valid, pd_stat(ep, .rx));
        try std.testing.expectEqual(ep_type, test_usb.epr[ep] & Epr.rw_mask);
    };
}

// --- The host model and the bench device: a replay through the real controller ---

/// The bench image's vendor interface (examples/wch/ch32v/src/usb_bench_pma.zig): writes up
/// to 72 bytes are accepted, reads return a pattern, and the log read returns up to 256 bytes.
const TestBenchVendor = struct {
    pub const Descriptor = extern struct {
        itf: descriptor.Interface,
        ep_out: descriptor.Endpoint,
        ep_in: descriptor.Endpoint,
    };

    var reply: [256]u8 = undefined;
    /// The length the next log read returns, at most wLength.
    var log_len: usize = 256;
    var delivered: usize = 0;

    pub const Runtime = struct {
        pub const handlers: usb.DriverHandlers(Descriptor, @This()) = .{ .ep_out = idle, .ep_in = idle };
        pub const class_data_len = 72;

        pub fn init(_: *@This(), _: TestBenchVendor, _: *const Descriptor, _: *usb.DeviceInterface) void {}

        pub fn class_request(_: *@This(), setup: *const types.SetupPacket) ?[]const u8 {
            if (setup.request_type.type != .vendor) return usb.nak;
            const len: usize = setup.length.native();
            const in = setup.request_type.direction == .in;
            switch (setup.request) {
                // echo_write, set_params, clear_stats
                0x01, 0x11, 0x12 => if (!in and len <= 72) return usb.ack,
                // echo_read
                0x02 => if (in and len >= 1 and len <= 72) {
                    for (reply[0..len], 0..) |*b, i| b.* = @truncate(i *% 3 +% setup.value.native());
                    return reply[0..len];
                },
                // get_log
                0x10 => if (in) {
                    const n = @min(len, log_len);
                    for (reply[0..n], 0..) |*b, i| b.* = @truncate(i);
                    return reply[0..n];
                },
                // get_stats
                0x13 => if (in) return reply[0..@min(len, 140)],
                else => {},
            }
            return usb.nak;
        }

        pub fn class_data(_: *@This(), _: *const types.SetupPacket, _: []const u8) bool {
            delivered += 1;
            return true;
        }

        fn idle(_: *@This(), _: types.Endpoint.Num) void {}
    };

    pub fn driver_info(
        _: TestBenchVendor,
        comptime _: usb.DeviceCapabilities,
        alloc: *usb.DescriptorAllocator,
    ) usb.DriverInfo(Descriptor) {
        return .{
            .Runtime = Runtime,
            .descriptor = .{
                .itf = .{
                    .interface_number = alloc.next_itf(),
                    .alternate_setting = 0,
                    .num_endpoints = 2,
                    .interface_triple = .vendor_specific,
                    .interface_s = 0,
                },
                .ep_out = .bulk(.{ .dir = .out, .num = .ep4 }, 64),
                .ep_in = .bulk(.{ .dir = .in, .num = .ep4 }, 64),
            },
        };
    }
};

/// The bench image's device. Its replays start from a close that re-enumerates, so every
/// close stops the function, as a close with output in flight does.
const TestBenchDevice = PolledConfigured(.{}, .{ .retire_in_place = false }, .{
    .bcd_usb = .v2_00,
    .device_triple = .{ .class = .Miscellaneous, .subclass = 2, .protocol = 1 },
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 0x000A, .str = "bench" },
    .bcd_device = .v1_00,
    .serial = "h1617usb",
    .device_capabilities = device_capabilities,
}, usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{}, .bench = TestBenchVendor{} },
));

const HostResult = enum { ok, stall, no_handshake, timeout };

/// Polls between host transactions: the most a transfer waits for the device.
const host_polls = 64;

/// The host's side of one control transfer through the register model: the SETUP, the
/// data packets (OUT at alternating PIDs from DATA1, or IN until a short packet or wLength)
/// and the status stage, each retried on NAK with a poll in between (USB 2.0 §8.5.3).
fn host_control(dev: *TestBenchDevice, ctl: *TestBenchDevice.Controller, setup: [8]u8, out: []const u8, in_buf: []u8) HostResult {
    const ignored = test_usb.ignored_setups + test_usb.discarded_setups + test_usb.bulk_ignored_setups;
    test_usb.deliver(.{ .setup = setup });
    if (test_usb.ignored_setups + test_usb.discarded_setups + test_usb.bulk_ignored_setups != ignored)
        return .no_handshake;
    const length = std.mem.readInt(u16, setup[6..8], .little);
    const is_in = setup[0] & 0x80 != 0;
    if (!is_in) {
        var pid: u1 = 1;
        var offset: usize = 0;
        while (offset < out.len) {
            const chunk = out[offset..@min(out.len, offset + 64)];
            var tries: usize = 0;
            while (true) : (tries += 1) {
                if (tries == host_polls) return .timeout;
                const before = test_usb.epr[0];
                if (stat_of(before, .rx) == .stall) return .stall;
                test_usb.deliver(.{ .out_pid = .{ .pid = pid, .bytes = chunk } });
                if ((test_usb.epr[0] ^ before) & Epr.dtog_rx != 0) break;
                dev.poll(false, ctl);
            }
            pid ^= 1;
            offset += chunk.len;
        }
        // Status IN.
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (tries == host_polls) return .timeout;
            switch (stat_of(test_usb.epr[0], .tx)) {
                .stall => return .stall,
                .valid => {
                    if (Btable.get_tx_count(0) != 0) return .stall;
                    test_usb.deliver(.in_done);
                    break;
                },
                else => dev.poll(false, ctl),
            }
        }
    } else {
        var got: usize = 0;
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (tries == host_polls) return .timeout;
            switch (stat_of(test_usb.epr[0], .tx)) {
                .stall => return .stall,
                .valid => {
                    const n = Btable.get_tx_count(0);
                    Pma.read_bytes(Pma.read16(Btable.tx_addr_offset(0)), in_buf[got..], @min(n, in_buf.len - got));
                    test_usb.deliver(.in_done);
                    got += n;
                    tries = 0;
                    if (n < 64 or got >= length) break;
                },
                else => dev.poll(false, ctl),
            }
        }
        // Status OUT, a zero-length DATA1.
        tries = 0;
        while (true) : (tries += 1) {
            if (tries == host_polls) return .timeout;
            const before = test_usb.epr[0];
            if (stat_of(before, .rx) == .stall) return .stall;
            test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = "" } });
            if ((test_usb.epr[0] ^ before) & Epr.dtog_rx != 0) break;
            dev.poll(false, ctl);
        }
    }
    for (0..4) |_| dev.poll(false, ctl);
    return .ok;
}

fn host_setup(bm: u8, req: u8, value: u16, index: u16, length: u16) [8]u8 {
    var s: [8]u8 = undefined;
    s[0] = bm;
    s[1] = req;
    std.mem.writeInt(u16, s[2..4], value, .little);
    std.mem.writeInt(u16, s[4..6], index, .little);
    std.mem.writeInt(u16, s[6..8], length, .little);
    return s;
}

/// Bus reset, SET_ADDRESS and SET_CONFIGURATION(1) through the host model.
fn host_enumerate(dev: *TestBenchDevice, ctl: *TestBenchDevice.Controller) !void {
    test_usb.flags |= ISTR_RST;
    dev.poll(false, ctl);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(HostResult.ok, host_control(dev, ctl, host_setup(0x80, 6, 0x0100, 0, 18), "", buf[0..18]));
    try std.testing.expectEqual(HostResult.ok, host_control(dev, ctl, host_setup(0, 5, 9, 0, 0), "", &.{}));
    try std.testing.expectEqual(HostResult.ok, host_control(dev, ctl, host_setup(0, 9, 1, 0, 0), "", &.{}));
    try std.testing.expect(ctl.drivers() != null);
}

/// One control transfer the host model sends: its SETUP, the data a write sends, the
/// length a read takes, and how the host expects it to end.
const HostTransfer = struct { setup: [8]u8, out: []const u8 = "", in_len: u16 = 0, expect: HostResult = .ok };

/// What a usbser.sys open plausibly sends after the re-enumeration: GET_LINE_CODING,
/// SET_LINE_CODING (38400 8N1), SET_CONTROL_LINE_STATE with DTR and RTS, then the line
/// coding again as SetCommState sets it, and a last GET_LINE_CODING. The order is a
/// hypothesis, not a bus capture.
const usbser_open = [_]HostTransfer{
    .{ .setup = host_setup(0xA1, 0x21, 0, 0, 7), .in_len = 7 },
    .{ .setup = host_setup(0x21, 0x20, 0, 0, 7), .out = &.{ 0x00, 0x96, 0, 0, 0, 0, 8 } },
    .{ .setup = host_setup(0x21, 0x22, 3, 0, 0) },
    .{ .setup = host_setup(0x21, 0x20, 0, 0, 7), .out = &.{ 0x00, 0x96, 0, 0, 0, 0, 8 } },
    .{ .setup = host_setup(0xA1, 0x21, 0, 0, 7), .in_len = 7 },
};

/// The terminal's close: SET_CONTROL_LINE_STATE with DTR low.
const usbser_close = host_setup(0x21, 0x22, 0, 0, 0);

// --- Replay of a terminal open that failed after a re-enumeration ---
//
// The device log of the failure: a session opened and closed (the close re-enumerates),
// the host enumerated the fresh attachment and read its strings, and 1.85 s later the
// terminal's open sent one GET_LINE_CODING, which was answered; nothing more came until
// the next open 960 ms later, which was served. A normal open sends its next request
// about 250 µs after the previous one ends. The host saw the open fail (Windows error 31).

/// A control read through the host model up to the host's ACK of its status OUT, with no
/// poll after that ACK: the state the host's next SETUP finds when the foreground is away
/// from `poll` (in a blocking UART log line, say) at that moment.
fn host_read_unpolled(dev: *TestBenchDevice, ctl: *TestBenchDevice.Controller, setup: [8]u8, in_buf: []u8) HostResult {
    const ignored = test_usb.ignored_setups + test_usb.discarded_setups + test_usb.bulk_ignored_setups;
    test_usb.deliver(.{ .setup = setup });
    if (test_usb.ignored_setups + test_usb.discarded_setups + test_usb.bulk_ignored_setups != ignored)
        return .no_handshake;
    return host_read_stages(dev, ctl, setup, in_buf, false);
}

/// What the idle bus between the strings and the open does in a replay.
const ReplayIdle = enum { quiet, suspend_resume };

/// Whether the foreground polls between the first GET_LINE_CODING's status OUT and the
/// host's next SETUP.
const ReplayGap = enum { no_poll, poll };

const ReplayOutcome = struct {
    first: HostResult,
    /// The open's second request, the next GET_LINE_CODING, tried three times by the host.
    second: HostResult,
    /// The host's tries at the second request's SETUP, up to the one handshaken.
    second_attempts: usize,
    /// EPR0 and the gate when the second request's first try came.
    epr0_at_second: u16,
    gate_at_second: Gate,
    /// The first request of the next open that failed, if any.
    next_open_failed: ?usize,
};

fn replay_failed_open(idle: ReplayIdle, gap: ReplayGap) !ReplayOutcome {
    var dev = pma_test_device(TestBenchDevice);
    var ctl: TestBenchDevice.Controller = .init;
    usb_detach.test_now_us = 1000;
    try host_enumerate(&dev, &ctl);
    var buf: [256]u8 = undefined;
    // The session before: its open, then the close that detaches.
    for (usbser_open) |t| try std.testing.expectEqual(t.expect, host_control(&dev, &ctl, t.setup, t.out, buf[0..t.in_len]));
    _ = host_control(&dev, &ctl, usbser_close, "", &.{});
    try std.testing.expect(!test_usb.attached);
    // The hold, the attach, the enumeration and the host's string reads.
    usb_detach.test_now_us += usb_detach.pma_hold_us + 1;
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.attached);
    try host_enumerate(&dev, &ctl);
    for ([_]u16{ 0x0300, 0x0301, 0x0302, 0x0300, 0x0301, 0x0302 }) |value| {
        const index: u16 = if (value == 0x0300) 0 else 0x0409;
        try std.testing.expectEqual(HostResult.ok, host_control(&dev, &ctl, host_setup(0x80, 6, value, index, 255), "", &buf));
    }
    // The idle bus: no traffic, the foreground polling.
    switch (idle) {
        .quiet => {},
        .suspend_resume => {
            test_usb.flags |= ISTR_SUSP;
            for (0..4) |_| dev.poll(false, &ctl);
            test_usb.flags |= ISTR_WKUP;
            for (0..4) |_| dev.poll(false, &ctl);
        },
    }
    for (0..16) |_| dev.poll(false, &ctl);
    const get_line_coding = host_setup(0xA1, 0x21, 0, 0, 7);
    var out: ReplayOutcome = undefined;
    out.first = host_read_unpolled(&dev, &ctl, get_line_coding, buf[0..7]);
    if (gap == .poll) dev.poll(false, &ctl);
    out.epr0_at_second = test_usb.epr[0];
    out.gate_at_second = gate.ep0;
    // The host retries a SETUP that gets no handshake, then fails the transfer.
    out.second = .no_handshake;
    out.second_attempts = 0;
    for (0..3) |_| {
        out.second_attempts += 1;
        const ignored = test_usb.ignored_setups + test_usb.discarded_setups + test_usb.bulk_ignored_setups;
        test_usb.deliver(.{ .setup = get_line_coding });
        if (test_usb.ignored_setups + test_usb.discarded_setups + test_usb.bulk_ignored_setups == ignored) {
            out.second = host_read_stages(&dev, &ctl, get_line_coding, buf[0..7], true);
            break;
        }
    }
    for (0..16) |_| dev.poll(false, &ctl);
    // The next open, as the host sent it 960 ms later.
    out.next_open_failed = null;
    for (usbser_open, 0..) |t, i| {
        if (host_control(&dev, &ctl, t.setup, t.out, buf[0..t.in_len]) != t.expect) {
            out.next_open_failed = i;
            break;
        }
    }
    return out;
}

/// The data and status stages of a control read whose SETUP the device has acknowledged,
/// then a few polls unless `settle` is false.
fn host_read_stages(dev: *TestBenchDevice, ctl: *TestBenchDevice.Controller, setup: [8]u8, in_buf: []u8, settle: bool) HostResult {
    const length = std.mem.readInt(u16, setup[6..8], .little);
    var got: usize = 0;
    var tries: usize = 0;
    while (true) : (tries += 1) {
        if (tries == host_polls) return .timeout;
        switch (stat_of(test_usb.epr[0], .tx)) {
            .stall => return .stall,
            .valid => {
                const n = Btable.get_tx_count(0);
                Pma.read_bytes(Pma.read16(Btable.tx_addr_offset(0)), in_buf[got..], @min(n, in_buf.len - got));
                test_usb.deliver(.in_done);
                got += n;
                tries = 0;
                if (n < 64 or got >= length) break;
            },
            else => dev.poll(false, ctl),
        }
    }
    tries = 0;
    while (true) : (tries += 1) {
        if (tries == host_polls) return .timeout;
        const before = test_usb.epr[0];
        if (stat_of(before, .rx) == .stall) return .stall;
        test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = "" } });
        if ((test_usb.epr[0] ^ before) & Epr.dtog_rx != 0) break;
        dev.poll(false, ctl);
    }
    if (settle) for (0..4) |_| dev.poll(false, ctl);
    return .ok;
}

test "USBD serves the open after a re-enumeration when the foreground polls between its requests" {
    for ([_]ReplayIdle{ .quiet, .suspend_resume }) |idle| {
        const out = try replay_failed_open(idle, .poll);
        try std.testing.expectEqual(HostResult.ok, out.first);
        try std.testing.expectEqual(HostResult.ok, out.second);
        try std.testing.expectEqual(null, out.next_open_failed);
    }
}

// The failure in the device log, replayed: the first GET_LINE_CODING is answered and its
// status OUT ACKed by the hardware, which latches CTR_RX. A port that gates that latch (EP0
// BULK-typed, CTR_RX held, CTRM clear) until `poll` leaves the host's next SETUP, about
// 250 µs later, an endpoint that ignores a SETUP (RM v2.5 §21.3.6) with CTR_RX held, under
// which the model discards one (§21.2.2 for a SETUP's own latch; for an OUT latch H14);
// no handshake, three tries, the transfer fails. The window is the foreground's time away
// from `poll`, whatever the bus did before. The service moves the unlistened status OUT
// ("EP0 OUT latches that no stage follows" in docs/design/usb-device.md), so the SETUP is
// handshaken at its first try.
test "USBD answers the host's next SETUP that comes before the poll after a control read's status OUT" {
    var unanswered: usize = 0;
    for ([_]ReplayIdle{ .quiet, .suspend_resume }) |idle| {
        const out = try replay_failed_open(idle, .no_poll);
        if (out.second != .ok) std.debug.print("replay ({t} idle bus): first {t}, second {t}; EPR0 0x{x:0>4} gate {t} at the second; next open first failed request {?}\n", .{
            idle, out.first, out.second, out.epr0_at_second, out.gate_at_second, out.next_open_failed,
        });
        try std.testing.expectEqual(HostResult.ok, out.first);
        try std.testing.expectEqual(null, out.next_open_failed);
        if (out.second != .ok) unanswered += 1 else try std.testing.expectEqual(1, out.second_attempts);
    }
    try std.testing.expectEqual(0, unanswered);
}

// --- EP0 OUT latches that no stage follows ("Merged-stage host tests") ---

const pd_chunk_64: [64]u8 = @splat(0xA1);
const pd_chunk_18: [18]u8 = @splat(0xA3);
const pd_chunk_10: [10]u8 = @splat(0xA2);

/// A control-read controller that answers each request with `chunks` in order: the first
/// under the SETUP's hold, each next one from the IN completion before it.
const PdReadController = struct {
    chunks: []const []const u8,
    next: usize = 0,
    setups: usize = 0,
    requests: [4][8]u8 = undefined,
    in_buffers: usize = 0,

    pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, packet: *const types.SetupPacket) void {
        self.requests[self.setups] = @bitCast(packet.*);
        self.setups += 1;
        self.next = 1;
        _ = itf.ep_writev(.ep0, &.{self.chunks[0]});
    }

    pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
        if (ep.num != .ep0 or ep.dir != .in) return;
        self.in_buffers += 1;
        if (self.next < self.chunks.len) {
            _ = itf.ep_writev(.ep0, &.{self.chunks[self.next]});
            self.next += 1;
        }
    }

    pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
};

/// The HAL's EPR0 writes from log entry `from` that clear CTR_RX.
fn pd_hal_rx_clears(from: usize) usize {
    var n: usize = 0;
    for (test_usb.epr0_log[from..test_usb.epr0_log_len]) |entry| n += @intFromBool(!entry.service and entry.value & Epr.ctr_rx == 0);
    return n;
}

fn pd_expect_not_stalled() !void {
    try std.testing.expect(test_usb.stat(.rx) != .stall);
    try std.testing.expect(test_usb.stat(.tx) != .stall);
}

/// EP0 just after a move: CTR_RX clear, a control endpoint at RX NAK, the gate open with
/// CTRM set, and the record set.
fn pd_expect_moved() !void {
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try pd_expect_open();
    try std.testing.expect(gate.ctrm);
    try std.testing.expect(pending_has(.rx, 0));
}

/// SETUP B is latched, not discarded, and gated.
fn pd_expect_setup_gated(discarded: usize) !void {
    try std.testing.expectEqual(Epr.ctr_rx | Epr.setup, test_usb.epr[0] & (Epr.ctr_rx | Epr.setup));
    try std.testing.expectEqual(discarded, test_usb.discarded_setups);
    try pd_expect_gated();
}

const PdReadCase = enum { short, zlp, outside_hold, tx_pending, early };

fn expect_status_out_moved(comptime case: PdReadCase) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: PdReadController = .{ .chunks = switch (case) {
        .short => &.{&pd_chunk_18},
        .zlp => &.{ &pd_chunk_64, "" },
        .outside_hold, .tx_pending => &.{ &pd_chunk_64, &pd_chunk_10 },
        .early => &.{ &pd_chunk_64, &pd_chunk_64 },
    } };
    test_usb.deliver(.{ .setup = if (case == .short) test_get_descriptor else test_get_long_descriptor });
    dev.poll(false, &ctl);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
    switch (case) {
        .short => {
            test_usb.deliver(.in_done);
            dev.poll(false, &ctl);
        },
        .zlp, .outside_hold, .tx_pending => {
            test_usb.deliver(.in_done);
            dev.poll(false, &ctl);
            // The last chunk, published outside the hold.
            try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
            test_usb.deliver(.in_done);
            if (case == .tx_pending) {
                try std.testing.expect(pending_has(.tx, 0));
            } else dev.poll(false, &ctl);
        },
        // The host ends the data stage with the first chunk still armed.
        .early => {},
    }
    test_usb.deliver(.{ .out_done = "" });
    try pd_expect_moved();
    try std.testing.expect(!gate.moved_lost_setup);

    // SETUP B before any poll: latched on a control endpoint, and gated.
    test_usb.deliver(.{ .setup = test_get_descriptor });
    try pd_expect_setup_gated(0);
    try std.testing.expect(!Device.ep0_current(&dev.interface));
    const logged = test_usb.epr0_log_len;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, pd_hal_rx_clears(logged));
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expect(!dev.ep0_owned);
    try pd_expect_not_stalled();
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expectEqual(1, ctl.setups);
    try pd_expect_setup_gated(0);
    // B's first IN token is not answered with A's chunk.
    const ins = test_usb.ins_len;
    test_usb.deliver(.in_done);
    try std.testing.expectEqual(ins, test_usb.ins_len);

    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqualSlices(u8, &test_get_descriptor, &ctl.requests[1]);
    try std.testing.expectEqual(0, test_usb.detaches);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.setups);
}

test "USBD service moves a control read's status OUT and leaves EP0 a control endpoint" {
    inline for (comptime std.enums.values(PdReadCase)) |case| try expect_status_out_moved(case);
}

const PdNoListen = enum { unowned, set_configuration, control_write };

/// EP0 with an OUT latch no stage follows: unowned, a no-data request with its status IN
/// armed after the release, and a control write after its last packet's status IN was.
fn pd_no_listen_setup(comptime case: PdNoListen, dev: anytype, writer: *usb_detach.testing.Writer, reader: *TestPmaController) !void {
    switch (case) {
        .unowned => {},
        .set_configuration => {
            test_usb.deliver(.{ .setup = test_set_configuration });
            dev.poll(false, reader);
            try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
            try std.testing.expect(dev.ep0_owned);
        },
        .control_write => {
            try pd_write_setup(dev, writer, test_set_line_coding);
            test_usb.deliver(.{ .out_done = &test_line_coding });
            dev.poll(false, writer);
            try std.testing.expectEqual(1, writer.packets);
            try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
            try std.testing.expect(!gate.expect_data);
        },
    }
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    test_usb.deliver(.{ .out_done = "" });
    try pd_expect_moved();
}

test "USBD service moves an EP0 OUT that comes with no listen" {
    const Device = Polled(.{}, .{});
    inline for (comptime std.enums.values(PdNoListen)) |case| {
        {
            // The poll drops the record of an unowned EP0, and refuses the owned request
            // outside a hold.
            var dev = pma_test_device(Device);
            var writer: usb_detach.testing.Writer = .{};
            var reader: TestPmaController = .{ .request = .ack };
            try pd_no_listen_setup(case, &dev, &writer, &reader);
            dev.poll(false, &reader);
            try std.testing.expect(!pending_has(.rx, 0));
            try std.testing.expect(!dev.ep0_owned);
            try std.testing.expectEqual(0, test_usb.detaches);
            if (case == .unowned) try pd_expect_not_stalled() else try pd_expect_stalled();
            try std.testing.expectEqual(0, reader.status_in + writer.status_in);
        }
        {
            // A SETUP delivered before the poll is received.
            var dev = pma_test_device(Device);
            var writer: usb_detach.testing.Writer = .{};
            var reader: TestPmaController = .{ .request = .ack };
            try pd_no_listen_setup(case, &dev, &writer, &reader);
            test_usb.deliver(.{ .setup = test_set_address });
            try pd_expect_setup_gated(0);
            const setups = reader.setups;
            dev.poll(false, &reader);
            dev.poll(false, &reader);
            try std.testing.expectEqual(setups + 1, reader.setups);
            try std.testing.expectEqualSlices(u8, &test_set_address, &reader.requests[reader.setups - 1]);
            try std.testing.expectEqual(0, test_usb.detaches);
        }
    }
}

fn pd_latch_set_address_after_move() void {
    test_usb.deliver(.{ .setup = test_set_address });
}

test "USBD service moves the status OUT of a read that has ended" {
    const Device = Polled(.{}, .{});
    for (0..2) |case| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        if (case == 0) {
            // Ended at its status OUT, moved by the service and taken from the record.
            ctl.after_events = &.{ .in_done, .{ .out_done = "" } };
            test_usb.deliver(.{ .setup = test_get_descriptor });
            dev.poll(false, &ctl);
            try std.testing.expect(pending_has(.rx, 0));
            dev.poll(false, &ctl);
        } else {
            // The host takes A's reply, its status OUT is moved into a record, and SETUP B
            // latches after the move. The poll takes the record and finds A no longer
            // current (B latched): A is retired, and the record of A's OUT is dropped.
            ctl.after_events = &.{ .in_done, .{ .out_done = "" }, .{ .setup = test_set_address } };
            test_usb.deliver(.{ .setup = test_get_descriptor });
            dev.poll(false, &ctl);
            try std.testing.expect(dev.ep0_owned);
            try std.testing.expect(pending_has(.rx, 0));
            try std.testing.expect(!gate.moved_lost_setup);
            try pd_expect_setup_gated(0);
            try std.testing.expectEqual(1, ctl.setups);
            // The record is taken first and dropped, with no STALL; B stays gated.
            ctl.after_events = &.{};
            ctl.after_answer = null;
            ctl.request = .ack;
            dev.poll(false, &ctl);
            try std.testing.expect(!pending_has(.rx, 0));
            try std.testing.expectEqual(1, ctl.setups);
            try pd_expect_not_stalled();
            try pd_expect_setup_gated(0);
            // B is served once.
            dev.poll(false, &ctl);
            try std.testing.expectEqualSlices([8]u8, &.{ test_get_descriptor, test_set_address }, ctl.requests[0..ctl.setups]);
            test_usb.deliver(.in_done);
            dev.poll(false, &ctl);
            try std.testing.expectEqual(1, ctl.status_in);
            try std.testing.expectEqual(2, ctl.setups);
        }
        try std.testing.expect(!dev.ep0_owned);
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        // An OUT at the PID DTOG_RX holds is moved and dropped.
        test_usb.deliver(.{ .out_done = "" });
        try pd_expect_moved();
        dev.poll(false, &ctl);
        try std.testing.expect(!pending_has(.rx, 0));
        try pd_expect_not_stalled();
        try std.testing.expectEqual(0, test_usb.detaches);
        try pd_expect_open();
    }
}

test "USBD service gates an EP0 OUT while a data listen is recorded" {
    const Device = Polled(.{}, .{});
    {
        // The listen recorded under the SETUP's hold; the packet completes between the
        // release clear and `publish_rx`.
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        test_usb.deliver(.{ .setup = test_set_line_coding });
        test_usb.after_rx_clear = .{ .out_done = &test_line_coding };
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.after_rx_clear == null);
        try std.testing.expectEqual(1, ctl.setups);
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expect(gate.expect_data);
        try pd_expect_gated();
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices(types.PacketLength, &.{7}, ctl.delivered());
        try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
        try std.testing.expect(!gate.expect_data);
        try std.testing.expectEqual(0, test_usb.expect_data_unmasked);
    }
    {
        // A listen published outside a hold sets the flag in the arm's section.
        // The state a controller that listens after its SETUP callback leaves.
        var dev = pma_test_device(Device);
        const packet: types.SetupPacket = @bitCast(test_set_line_coding);
        dev.control.setup(&packet);
        dev.ep0_owned = true;
        dev.reset_ep0_data();
        try std.testing.expect(!gate.expect_data);
        Device.ep_listen(&dev.interface, .ep0, 64);
        try std.testing.expect(gate.expect_data);
        try std.testing.expectEqual(Stat.valid, test_usb.stat(.rx));
        test_usb.deliver(.{ .out_done = &test_line_coding });
        try std.testing.expect(!pending_has(.rx, 0));
        try pd_expect_gated();
        try std.testing.expectEqual(0, test_usb.expect_data_unmasked);
    }
    // The second packet of a 72-byte write, recorded under the first packet's hold.
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 } };
    try pd_write_setup(&dev, &ctl, test_set_report_72);
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } });
    try pd_expect_gated();
    test_usb.after_rx_clear = .{ .out_pid = .{ .pid = 0, .bytes = test_report_72[64..] } };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.after_rx_clear == null);
    try std.testing.expectEqualSlices(types.PacketLength, &.{64}, ctl.delivered());
    try std.testing.expect(!pending_has(.rx, 0));
    try pd_expect_gated();
    dev.poll(false, &ctl);
    try std.testing.expectEqualSlices(types.PacketLength, &.{ 64, 8 }, ctl.delivered());
    try std.testing.expectEqualSlices(u8, &test_report_72, ctl.data[0..ctl.len]);
    // After the last packet is taken, a stray OUT is moved.
    try std.testing.expect(!gate.expect_data);
    test_usb.deliver(.{ .out_done = "" });
    try pd_expect_moved();
    try std.testing.expect(test_usb.expect_data_writes > 0);
    try std.testing.expectEqual(0, test_usb.expect_data_unmasked);
}

test "USBD release moves an unlistened latch that came while CTRM was clear" {
    const Device = Polled(.{}, .{});
    // At a SET_CONFIGURATION's release before its status IN, and at a read's release
    // before its reply.
    for ([_]bool{ false, true }) |read| {
        var dev = pma_test_device(Device);
        test_usb.irq_edge = true;
        var ctl: TestPmaController = .{ .request = if (read) .reply else .ack };
        test_usb.deliver(.{ .setup = if (read) test_get_descriptor else test_set_configuration });
        // A stray OUT completes between the release write and the setting of CTRM: no
        // interrupt edge follows it.
        test_usb.after_rx_clear = .{ .out_done = "" };
        const dispatches = irq_share.testing.dispatches;
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.after_rx_clear == null);
        try std.testing.expectEqual(dispatches, irq_share.testing.dispatches);
        // The release's own read moved it, `after_release` refused the request from the
        // toggle, and nothing was armed.
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try std.testing.expect(pending_has(.rx, 0));
        try std.testing.expect(!dev.ep0_owned);
        try std.testing.expectEqual(@as(?types.PacketLength, 0), ctl.written);
        try std.testing.expectEqual(null, pd_first_tx_valid(logged));
        try pd_expect_open();
        try pd_expect_stalled();
        // The record finds EP0 unowned and is dropped.
        dev.poll(false, &ctl);
        try std.testing.expect(!pending_has(.rx, 0));
        try pd_expect_stalled();
        try std.testing.expectEqual(0, test_usb.detaches);
        try std.testing.expectEqual(1, ctl.setups);
    }
}

test "USBD poll takes a move record before the SETUP gated after it" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    test_usb.deliver(.{ .setup = test_get_descriptor });
    dev.poll(false, &ctl);
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    test_usb.deliver(.{ .out_done = "" });
    try pd_expect_moved();
    test_usb.deliver(.{ .setup = test_get_descriptor });
    try pd_expect_setup_gated(0);
    // The read is not current once B is visible.
    try std.testing.expect(dev.ep0_owned);
    try std.testing.expect(!Device.ep0_current(&dev.interface));
    dev.poll(false, &ctl);
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expect(!dev.ep0_owned);
    try std.testing.expectEqual(1, ctl.setups);
    try pd_expect_setup_gated(0);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.setups);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqual(0, test_usb.detaches);
}

fn pd_b_during_service() void {
    test_usb.on_service_epr_read = null;
    test_usb.deliver(.{ .setup = test_get_descriptor });
}

test "USBD retries a SETUP sent while a status OUT is held, then serves it" {
    const Device = Polled(.{}, .{});
    for ([_]bool{ true, false }) |held| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        if (held) {
            irq_share.testing.held = true;
            test_usb.deliver(.{ .out_done = "" });
            try std.testing.expect(test_usb.epr[0] & Epr.ctr_rx != 0);
            // B gets no handshake under the held latch.
            test_usb.deliver(.{ .setup = test_get_descriptor });
            try std.testing.expectEqual(1, test_usb.discarded_setups);
            irq_share.testing.release();
        } else {
            // B comes between the service's read and its write.
            test_usb.on_service_epr_read = pd_b_during_service;
            test_usb.deliver(.{ .out_done = "" });
            try std.testing.expect(test_usb.on_service_epr_read == null);
            try std.testing.expectEqual(1, test_usb.discarded_setups);
        }
        try pd_expect_moved();
        try std.testing.expect(!gate.moved_lost_setup);
        // B's retry is received, and served once the read has ended.
        test_usb.deliver(.{ .setup = test_get_descriptor });
        try pd_expect_setup_gated(1);
        dev.poll(false, &ctl);
        try std.testing.expect(!dev.ep0_owned);
        try std.testing.expectEqual(1, ctl.setups);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(2, ctl.setups);
        try std.testing.expectEqual(0, test_usb.detaches);
    }
}

test "USBD receives a SETUP after a STALL with no EP0 OUT latch held" {
    const Device = Polled(.{}, .{});
    for ([_]bool{ false, true }) |latches| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .refuse };
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        try pd_expect_stalled();
        test_usb.out_at_stall_latches = latches;
        test_usb.deliver(.{ .out_done = "" });
        if (latches) {
            // A part that latches an OUT at STALL: the latch is moved, and dropped.
            try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
            try std.testing.expect(pending_has(.rx, 0));
            try pd_expect_open();
            dev.poll(false, &ctl);
            try std.testing.expect(!pending_has(.rx, 0));
        } else {
            try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
            try std.testing.expect(!pending_has(.rx, 0));
        }
        try pd_expect_stalled();
        test_usb.deliver(.{ .setup = test_set_address });
        try pd_expect_setup_gated(0);
        ctl.request = .ack;
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{ test_get_descriptor, test_set_address }, ctl.requests[0..ctl.setups]);
        try std.testing.expectEqual(0, test_usb.detaches);
    }
}

fn pd_status_out() void {
    test_usb.deliver(.{ .out_done = "" });
}

/// Just after the reply's arm: at the post-write check's ISTR read, its last access.
fn pd_status_out_after_reply_arm() void {
    test_usb.on_istr_read = .{ .action = pd_reply_taken_then_status_out };
}

/// At `publish_rx`'s `ep0_current` check, whose ISTR read follows the post-write check's.
fn pd_status_out_before_publish() void {
    test_usb.on_istr_read = .{ .nth = 2, .action = pd_reply_taken_then_status_out };
}

test "USBD publish_rx arms nothing over a status OUT moved after the release check" {
    const Device = Polled(.{}, .{});
    for ([_]*const fn () void{ pd_status_out_after_reply_arm, pd_status_out_before_publish }) |arm| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        pd_arm_at_reply_arm(arm);
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_epr0_write == null);
        try std.testing.expect(test_usb.on_epr_read == null and test_usb.on_istr_read == null);
        try std.testing.expectEqual(@as(?types.PacketLength, 64), ctl.written);
        try std.testing.expectEqual(1, test_usb.ins_len);
        // The service moved the status OUT before `publish_rx`, which armed nothing.
        try std.testing.expect(pending_has(.rx, 0));
        try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
        try std.testing.expectEqual(0, pd_dtog(.rx));
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try pd_expect_open();
        dev.poll(false, &ctl);
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expect(!dev.ep0_owned);
        try pd_expect_not_stalled();
        // The retransmitted status OUT (DATA1) is ACKed unwritten.
        test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = "" } });
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try std.testing.expect(!pending_has(.rx, 0));
        ctl.after_events = &.{};
        ctl.after_answer = null;
        test_usb.deliver(.{ .setup = test_get_descriptor });
        try pd_expect_setup_gated(0);
        dev.poll(false, &ctl);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(2, ctl.setups);
        try pd_expect_not_stalled();
        try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
        try std.testing.expectEqual(0, test_usb.detaches);
    }
}

fn pd_setup_b_once_moved() void {
    test_usb.deliver(.{ .setup = test_get_descriptor });
}

/// At `handle_ep0`'s opening read: the service is released, and B is delivered once the
/// section's move is written.
fn pd_release_and_arm_b() void {
    pd_unhold_and_raise();
    test_usb.on_epr0_write = .{ .action = pd_setup_b_once_moved };
}

test "USBD poll moves an unlistened latch in its own masked section and keeps a SETUP gated after it" {
    const Device = Polled(.{}, .{});
    for ([_]bool{ true, false }) |late| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        irq_share.testing.held = true;
        test_usb.deliver(.{ .out_done = "" });
        try std.testing.expect(test_usb.epr[0] & Epr.ctr_rx != 0);
        const gates = gate.late_gates;
        if (late) {
            test_usb.on_epr_read = .{ .action = pd_release_and_arm_b };
        } else {
            irq_share.testing.release();
            try pd_expect_moved();
            test_usb.deliver(.{ .setup = test_get_descriptor });
        }
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_epr0_write == null);
        if (late) {
            const first = test_usb.epr0_log[logged];
            try std.testing.expect(!first.service and first.masked);
            try std.testing.expectEqual(epr0_move, first.value);
            try std.testing.expectEqual(1, pd_hal_rx_clears(logged));
        } else try std.testing.expectEqual(0, pd_hal_rx_clears(logged));
        try std.testing.expectEqual(gates + @intFromBool(late), gate.late_gates);
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expect(!dev.ep0_owned);
        try pd_expect_setup_gated(0);
        try std.testing.expectEqual(0, test_usb.detaches);
        try std.testing.expectEqual(1, ctl.setups);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(2, ctl.setups);
        try std.testing.expectEqual(0, test_usb.detaches);
    }
}

test "USBD releases a gated control-write data latch that a PMA overrun refused in the same poll" {
    const Device = Polled(.{}, .{});
    for ([_]bool{ false, true }) |setup_first| {
        var dev = pma_test_device(Device);
        var ctl: usb_detach.testing.Writer = .{};
        try pd_write_setup(&dev, &ctl, test_set_line_coding);
        test_usb.deliver(.{ .out_done = &test_line_coding });
        try pd_expect_gated();
        try std.testing.expect(gate.expect_data);
        // A SETUP while the data latch is held gets no handshake.
        if (setup_first) test_usb.deliver(.{ .setup = test_set_configuration });
        try std.testing.expectEqual(@intFromBool(setup_first), test_usb.discarded_setups);
        const gates = gate.late_gates;
        test_usb.flags |= ISTR_PMAOVR;
        dev.poll(false, &ctl);
        try std.testing.expectEqual(0, ctl.packets);
        try std.testing.expect(!dev.ep0_owned);
        try std.testing.expect(!gate.expect_data);
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
        try pd_expect_open();
        try pd_expect_stalled();
        try std.testing.expectEqual(gates, gate.late_gates);
        // The SETUP, or its retry, is received, gated and dispatched once.
        test_usb.deliver(.{ .setup = test_set_configuration });
        try pd_expect_setup_gated(@intFromBool(setup_first));
        dev.poll(false, &ctl);
        try std.testing.expectEqual(2, ctl.setups);
        dev.poll(false, &ctl);
        try std.testing.expectEqual(2, ctl.setups);
        try std.testing.expectEqual(0, ctl.packets);
        try std.testing.expectEqual(0, test_usb.detaches);
    }
}

/// Just after `after_release`'s EPR0 read of the SETUP's release, the 72-byte write's
/// second packet.
fn pd_tail_after_release_check() void {
    test_usb.on_epr_read = .{ .nth = 3, .action = pd_offer_report_tail };
}

test "USBD releases a gated data latch whose request after_release refused" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{ .listens = &.{ 64, 64 }, .during_setup = pd_tail_after_release_check };
    test_usb.deliver(.{ .setup = test_set_report_72 });
    // The first packet merges between the pre-release read and the clear.
    test_usb.bulk_gate_fails = true;
    test_usb.before_rx_clear = .{ .out_pid = .{ .pid = 1, .bytes = test_report_72[0..64] } };
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_rx_clear == null);
    try std.testing.expect(test_usb.on_epr_read == null);
    // The second packet was gated as listened before the refusal cleared the listen.
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expect(!dev.ep0_owned);
    try std.testing.expect(!gate.expect_data);
    try pd_expect_gated();
    try pd_expect_stalled();
    const gates = gate.late_gates;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try std.testing.expect(!pending_has(.rx, 0));
    try pd_expect_open();
    try pd_expect_stalled();
    try std.testing.expectEqual(gates, gate.late_gates);
    try std.testing.expectEqual(0, ctl.packets);
    test_usb.bulk_gate_fails = false;
    test_usb.deliver(.{ .setup = test_set_configuration });
    dev.poll(false, &ctl);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expectEqual(0, test_usb.detaches);
}

const PdMover = enum { service, late, release, after_clear };

/// The status OUT and a SETUP over it, delivered after the release clear.
fn pd_status_out_and_setup_over() void {
    test_usb.deliver(.{ .out_done = "" });
    test_usb.setup_over_held_out = true;
    test_usb.deliver(.{ .setup = test_set_address });
}

/// At the release clear, the first HAL write that leaves EP0's CTR_RX clear.
fn pd_status_out_and_setup_over_at_clear() void {
    if (test_usb.epr[0] & Epr.ctr_rx != 0) {
        test_usb.on_epr0_write = .{ .action = pd_status_out_and_setup_over_at_clear };
        return;
    }
    pd_status_out_and_setup_over();
}

fn pd_setup_over_held_out() void {
    test_usb.deliver(.{ .setup = test_set_address });
}

fn expect_lost_setup_reenumerates(comptime mover: PdMover, acked: bool) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    test_usb.setup_over_held_out_acked = acked;
    if (mover == .release) {
        test_usb.deliver(.{ .setup = test_get_descriptor });
        test_usb.on_epr0_write = .{ .action = pd_status_out_and_setup_over_at_clear };
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_epr0_write == null);
    } else {
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        irq_share.testing.held = true;
        test_usb.deliver(.{ .out_done = "" });
        try std.testing.expect(test_usb.epr[0] & Epr.ctr_rx != 0);
        test_usb.setup_over_held_out = true;
        switch (mover) {
            .after_clear => {
                // The SETUP lands between the mover's count read and its clear.
                test_usb.on_pma_read = .{ .offset = Btable.rx_count_offset(0), .action = pd_setup_over_held_out };
                irq_share.testing.release();
                try std.testing.expect(test_usb.on_pma_read == null);
            },
            else => {
                pd_setup_over_held_out();
                try std.testing.expectEqual(Epr.ctr_rx, test_usb.epr[0] & (Epr.ctr_rx | Epr.setup));
                try std.testing.expectEqual(8, pd_count0());
                if (mover == .service) irq_share.testing.release();
            },
        }
    }
    try std.testing.expectEqual(1, test_usb.setups_over_held_out);
    try std.testing.expectEqual(@intFromBool(!acked), test_usb.discarded_setups);
    const moved_before_poll = mover != .late;
    if (moved_before_poll) {
        try std.testing.expect(pending_has(.rx, 0));
        try std.testing.expect(gate.moved_lost_setup);
        // Unacknowledged, the host retries: the record comes first.
        if (!acked) {
            test_usb.deliver(.{ .setup = test_set_address });
            try pd_expect_setup_gated(1);
        }
    }
    const setups = ctl.setups;
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, test_usb.detaches);
    try std.testing.expectEqual(setups, ctl.setups);
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expect(!gate.moved_lost_setup);
    irq_share.testing.release();
    // The retry gated before the poll went with the re-enumeration's clear.
    try pd_expect_reenumerated();
    ctl.after_events = &.{};
    ctl.after_answer = null;
    try pd_expect_quiet_then_served(&dev, &ctl, setups);
}

/// EP0 as `reenumerate` leaves it at the end of the detach interval: CTR_RX clear, both
/// STAT at NAK, the record, `moved_lost_setup` and `ep0_expect_data` clear, and the gate
/// open with EP_TYPE CONTROL and CTRM set.
fn pd_expect_reenumerated() !void {
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.rx));
    try std.testing.expectEqual(Stat.nak, test_usb.stat(.tx));
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expect(!gate.moved_lost_setup);
    try std.testing.expect(!gate.expect_data);
    try pd_expect_open();
}

/// What the SIE does with the device's detach: nothing, set ISTR RESET, or set it and
/// clear the endpoint registers and DADDR.
const PdDetachKnobs = enum { none, reset, reset_clears };

fn pd_set_detach_knobs(knobs: PdDetachKnobs) void {
    test_usb.detach_sets_reset = knobs != .none;
    test_usb.reset_clears_regs = knobs == .reset_clears;
}

/// After one re-enumeration with `setups` dispatched: polls with no host reset dispatch
/// nothing and do not detach again (the first takes the reset branch when the detach set
/// ISTR RESET); after the host's bus reset a SETUP is served once.
fn pd_expect_quiet_then_served(dev: anytype, ctl: anytype, setups: usize) !void {
    const reset = test_usb.flags & ISTR_RST != 0;
    try std.testing.expectEqual(test_usb.detach_sets_reset, reset);
    for (0..3) |i| {
        dev.poll(false, ctl);
        if (i == 0 and reset) {
            try std.testing.expectEqual(0, test_usb.flags & ISTR_RST);
            try std.testing.expectEqual(1, test_usb.DADDR.read().EF);
            try std.testing.expectEqual(0, test_usb.DADDR.read().ADD);
        }
        try std.testing.expectEqual(setups, ctl.setups);
        try std.testing.expectEqual(1, test_usb.detaches);
        try pd_expect_open();
    }
    if (@hasField(@TypeOf(ctl.*), "request")) ctl.request = .ack;
    test_usb.flags |= ISTR_RST;
    dev.poll(false, ctl);
    try pd_expect_open();
    test_usb.deliver(.{ .setup = test_set_address });
    dev.poll(false, ctl);
    dev.poll(false, ctl);
    try std.testing.expectEqualSlices([8]u8, &.{test_set_address}, ctl.requests[setups..ctl.setups]);
    try std.testing.expectEqual(1, test_usb.detaches);
}

test "USBD re-enumerates once when a SETUP overwrites a held status OUT" {
    inline for (comptime std.enums.values(PdMover)) |mover| {
        for ([_]bool{ true, false }) |acked| try expect_lost_setup_reenumerates(mover, acked);
    }
    // The control: a status OUT with no SETUP over it is dropped, and a retransmission of
    // it after the move is ACKed unwritten.
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    test_usb.setup_over_held_out = true;
    test_usb.deliver(.{ .setup = test_get_descriptor });
    dev.poll(false, &ctl);
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    test_usb.deliver(.{ .out_done = "" });
    try pd_expect_moved();
    test_usb.deliver(.{ .out_pid = .{ .pid = 1, .bytes = "" } });
    try std.testing.expectEqual(0, pd_count0());
    try std.testing.expectEqual(0, test_usb.epr[0] & Epr.ctr_rx);
    try std.testing.expect(!gate.moved_lost_setup);
    dev.poll(false, &ctl);
    try std.testing.expect(!dev.ep0_owned);
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expectEqual(0, test_usb.detaches);
    try std.testing.expectEqual(0, test_usb.setups_over_held_out);
}

/// After the last data hold's clear: an unlistened OUT, then a SETUP that the move's clear
/// swallows.
fn pd_out_then_swallowed_setup() void {
    test_usb.deliver(.{ .out_done = "" });
    test_usb.before_rx_clear = .{ .setup = test_set_address };
}

fn pd_arm_out_then_swallowed_setup() void {
    test_usb.on_epr0_write = .{ .action = pd_out_then_swallowed_setup };
}

test "USBD re-enumerates once when a move and the release check both see a lost SETUP" {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: usb_detach.testing.Writer = .{};
    try pd_write_setup(&dev, &ctl, test_set_line_coding);
    test_usb.deliver(.{ .out_done = &test_line_coding });
    try pd_expect_gated();
    // Armed before the answer, whose status IN makes the release.
    ctl.after_read = pd_arm_out_then_swallowed_setup;
    test_usb.accept_setup_over = .out;
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.on_epr0_write == null);
    try std.testing.expect(test_usb.before_rx_clear == null);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(1, test_usb.detaches);
    // The record's lost SETUP went with the re-enumeration.
    try std.testing.expect(!pending_has(.rx, 0));
    try std.testing.expect(!gate.moved_lost_setup);
    dev.poll(false, &ctl);
    try std.testing.expectEqual(1, test_usb.detaches);
}

/// After the poll's ISTR reads and before `handle_ep0`'s opening read: a bus reset that
/// clears the endpoint registers.
fn pd_reset_clears_eprs() void {
    test_usb.epr = @splat(0);
    test_usb.flags |= ISTR_RST;
}

test "USBD leaves a latch a bus reset cleared under the gate to the reset branch" {
    const Device = Polled(.{}, .{});
    for ([_]bool{ false, true }) |record| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{ .request = .ack };
        if (record) {
            // A move record set before A's latch.
            var reader: TestPmaController = .{};
            test_usb.deliver(.{ .setup = test_get_descriptor });
            dev.poll(false, &reader);
            test_usb.deliver(.in_done);
            dev.poll(false, &reader);
            test_usb.deliver(.{ .out_done = "" });
            try pd_expect_moved();
        }
        test_usb.deliver(.{ .setup = test_set_address });
        try pd_expect_gated();
        test_usb.on_istr_read = .{ .nth = 2, .action = pd_reset_clears_eprs };
        const logged = test_usb.epr0_log_len;
        dev.poll(false, &ctl);
        try std.testing.expect(test_usb.on_istr_read == null);
        try std.testing.expectEqual(logged, test_usb.epr0_log_len);
        try std.testing.expectEqual(record, pending_has(.rx, 0));
        try std.testing.expectEqual(0, ctl.setups);
        try std.testing.expectEqual(0, test_usb.detaches);
        // The reset branch reconfigures EP0 and clears the record.
        dev.poll(false, &ctl);
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expect(!gate.moved_lost_setup);
        try pd_expect_open();
        test_usb.deliver(.{ .setup = test_set_address });
        dev.poll(false, &ctl);
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{test_set_address}, ctl.requests[0..ctl.setups]);
        try std.testing.expectEqual(0, test_usb.detaches);
    }
}

const PdReenumeratePath = enum { lost_record, data_release };

fn expect_reenumerates_once_without_reset(comptime path: PdReenumeratePath, knobs: PdDetachKnobs) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    const Ctl = if (path == .data_release) usb_detach.testing.Writer else TestPmaController;
    var ctl: Ctl = if (path == .data_release) .{ .listens = &.{ 64, 64, 64 } } else .{};
    switch (path) {
        .lost_record => {
            // The move's clear swallows a SETUP over the status OUT.
            test_usb.deliver(.{ .setup = test_get_descriptor });
            dev.poll(false, &ctl);
            test_usb.deliver(.in_done);
            dev.poll(false, &ctl);
            test_usb.accept_setup_over = .out;
            test_usb.before_rx_clear = .{ .setup = test_set_address };
            test_usb.deliver(.{ .out_done = "" });
            try std.testing.expect(pending_has(.rx, 0));
            try std.testing.expect(gate.moved_lost_setup);
        },
        .data_release => {
            // A SETUP over the second data packet's held CTR_RX, which the release clear
            // erases: `after_release` sees its SETUP bit.
            try pd_write_setup(&dev, &ctl, .{ 0x21, 0x09, 0, 2, 0, 0, 192, 0 });
            test_usb.deliver(.{ .out_done = test_report_72[0..64] });
            dev.poll(false, &ctl);
            test_usb.deliver(.{ .out_done = test_report_72[0..64] });
            test_usb.accept_setup_over = .out;
            test_usb.before_rx_clear = .{ .setup = test_set_line_coding };
        },
    }
    pd_set_detach_knobs(knobs);
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.before_rx_clear == null);
    try std.testing.expectEqual(1, test_usb.detaches);
    try pd_expect_reenumerated();
    try pd_expect_quiet_then_served(&dev, &ctl, ctl.setups);
}

test "USBD re-enumerates once with no host reset after the reattach" {
    inline for (comptime std.enums.values(PdReenumeratePath)) |path| {
        for (std.enums.values(PdDetachKnobs)) |knobs| try expect_reenumerates_once_without_reset(path, knobs);
    }
}

const PdRetry = enum { before_poll, during_detach, out_during_detach };

/// What the retry or the OUT delivered by a hook left: a SETUP latched and gated, or an
/// OUT that latched and that the service moved into the record.
var pd_retry_took: bool = false;

fn pd_retry_set_address() void {
    test_usb.deliver(.{ .setup = test_set_address });
    pd_retry_took = test_usb.epr[0] & (Epr.ctr_rx | Epr.setup) == Epr.ctr_rx | Epr.setup and
        gate.ep0 == .gated;
}

fn pd_unlistened_out() void {
    const naks = test_usb.naks;
    test_usb.deliver(.{ .out_done = &test_line_coding });
    pd_retry_took = test_usb.naks == naks and test_usb.epr[0] & Epr.ctr_rx == 0 and
        pending_has(.rx, 0) and test_usb.epr0_log[test_usb.epr0_log_len - 1].service;
}

fn expect_retry_not_dispatched(retry: PdRetry, knobs: PdDetachKnobs) !void {
    const Device = Polled(.{}, .{});
    var dev = pma_test_device(Device);
    var ctl: TestPmaController = .{};
    test_usb.deliver(.{ .setup = test_get_descriptor });
    dev.poll(false, &ctl);
    test_usb.deliver(.in_done);
    dev.poll(false, &ctl);
    // A SETUP over the held status OUT, unacknowledged: the move records the lost SETUP.
    irq_share.testing.held = true;
    test_usb.deliver(.{ .out_done = "" });
    test_usb.setup_over_held_out = true;
    test_usb.deliver(.{ .setup = test_set_address });
    irq_share.testing.release();
    try std.testing.expectEqual(1, test_usb.discarded_setups);
    try std.testing.expect(pending_has(.rx, 0));
    try std.testing.expect(gate.moved_lost_setup);
    pd_retry_took = false;
    switch (retry) {
        .before_poll => {
            pd_retry_set_address();
            try pd_expect_setup_gated(1);
        },
        .during_detach => test_usb.during_detach = pd_retry_set_address,
        .out_during_detach => test_usb.during_detach = pd_unlistened_out,
    }
    pd_set_detach_knobs(knobs);
    const setups = ctl.setups;
    dev.poll(false, &ctl);
    try std.testing.expect(test_usb.during_detach == null);
    // A reset that clears the registers leaves EP0 disabled in the interval: nothing latches.
    try std.testing.expectEqual(retry == .before_poll or knobs != .reset_clears, pd_retry_took);
    try std.testing.expectEqual(1, test_usb.detaches);
    try std.testing.expectEqual(setups, ctl.setups);
    try pd_expect_reenumerated();
    try pd_expect_quiet_then_served(&dev, &ctl, setups);
}

test "USBD does not dispatch a SETUP retry latched across a re-enumeration" {
    for (std.enums.values(PdRetry)) |retry| {
        for (std.enums.values(PdDetachKnobs)) |knobs| try expect_retry_not_dispatched(retry, knobs);
    }
}

test "USBD drops a lost-SETUP record with the latches a bus reset or a stop clears" {
    const Device = Polled(.{}, .{});
    for ([_]enum { bus_reset, stop }{ .bus_reset, .stop }) |by| {
        var dev = pma_test_device(Device);
        var ctl: TestPmaController = .{};
        test_usb.deliver(.{ .setup = test_get_descriptor });
        dev.poll(false, &ctl);
        test_usb.deliver(.in_done);
        dev.poll(false, &ctl);
        // A SETUP over the held status OUT, unacknowledged: the move records the lost SETUP.
        irq_share.testing.held = true;
        test_usb.deliver(.{ .out_done = "" });
        test_usb.setup_over_held_out = true;
        test_usb.deliver(.{ .setup = test_set_address });
        irq_share.testing.release();
        test_usb.setup_over_held_out = false;
        try std.testing.expect(pending_has(.rx, 0));
        try std.testing.expect(gate.moved_lost_setup);
        switch (by) {
            .bus_reset => {
                test_usb.flags |= ISTR_RST;
                dev.poll(false, &ctl);
            },
            .stop => {
                dev.stop();
                try std.testing.expect(!gate.moved_lost_setup);
                dev.start();
            },
        }
        try std.testing.expect(!pending_has(.rx, 0));
        try std.testing.expect(!gate.moved_lost_setup);
        try pd_expect_open();
        // The record went with the reset: the next request is served, with no re-enumeration
        // (`stop` removes the pull-up itself, once).
        const detaches = @intFromBool(by == .stop);
        try std.testing.expectEqual(detaches, test_usb.detaches);
        const setups = ctl.setups;
        ctl.request = .ack;
        test_usb.deliver(.{ .setup = test_set_address });
        dev.poll(false, &ctl);
        dev.poll(false, &ctl);
        try std.testing.expectEqualSlices([8]u8, &.{test_set_address}, ctl.requests[setups..ctl.setups]);
        try std.testing.expectEqual(detaches, test_usb.detaches);
    }
}

// ---- In-place session retirement ("WCH retirement without a fence") ----

/// The default configuration, which selects in-place retirement on USBD.
const InPlaceDevice = Polled(.{}, .{});

test "USBD selects in-place retirement by default" {
    try std.testing.expect(in_place_retirement);
}

/// The CDC session opened by a rise from Initial, which calls no hook, on an
/// enumerated in-place device.
fn pd_open_in_place(dev: *InPlaceDevice, probe: anytype) !void {
    pd_enumerate(dev, probe);
    pd_setup(dev, probe, usb_detach.testing.line_state(true));
    try std.testing.expectEqual(usb_detach.testing.Phase.open, probe.serial().?.session().phase);
}

/// The function is running with the pull-up on.
fn pd_expect_attached(dev: anytype) !void {
    try std.testing.expectEqual(0, test_usb.CNTR.read().FRES);
    try std.testing.expect(test_usb.attached);
    try std.testing.expectEqual(0, test_usb.detaches);
    try std.testing.expect(dev.detached == null);
    try std.testing.expect(dev.interface.live());
}

/// The function is held in forced reset with every interrupt masked and the pull-up removed.
fn pd_expect_stopped(dev: anytype) !void {
    try std.testing.expectEqual(TestCntr{ .FRES = 1 }, test_usb.CNTR.read());
    try std.testing.expect(!test_usb.attached);
    try std.testing.expectEqual(1, test_usb.detaches);
    try std.testing.expect(dev.detached != null);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
}

/// SET_LINE_CODING at `bit_rate` through `poll`: SETUP, data packet and status IN.
fn pd_set_bit_rate(dev: anytype, probe: anytype, bit_rate: u32) !void {
    pd_setup_only(dev, probe, @bitCast(test_set_line_coding));
    var coding = test_line_coding;
    std.mem.writeInt(u32, coding[0..4], bit_rate, .little);
    test_usb.deliver(.{ .out_done = &coding });
    dev.poll(false, probe);
    try std.testing.expectEqual(Stat.valid, test_usb.stat(.tx));
    test_usb.deliver(.in_done);
    dev.poll(false, probe);
    try std.testing.expectEqual(bit_rate, probe.serial().?.line_coding.bit_rate.native());
}

test "USBD in place: an idle DTR fall writes no endpoint and keeps the bus" {
    const t = usb_detach.testing;
    var dev = pma_test_device(InPlaceDevice);
    var probe: t.Probe = .{};
    try pd_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const out_ep = probe.bulk().out;
    const in_ep = probe.bulk().in;
    const open = serial.session().generation;
    try std.testing.expect(dev.st(@fromBackingInt(out_ep), .out).rx_armed);
    const out_before = test_usb.epr[out_ep];
    const in_before = test_usb.epr[in_ep];

    test_usb.data_epr_writes = 0;
    pd_setup(&dev, &probe, t.line_state(false));
    try std.testing.expectEqual(0, test_usb.data_epr_writes);
    try std.testing.expectEqual(out_before, test_usb.epr[out_ep]);
    try std.testing.expectEqual(in_before, test_usb.epr[in_ep]);
    try pd_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.closed, serial.session().phase);
    try std.testing.expect(serial.session().generation != open);
    try std.testing.expect(serial.session().tx_idle);
}

test "USBD in place: a DTR fall with a data or ZLP IN armed, or taken and unserved, detaches" {
    const t = usb_detach.testing;
    const Case = enum { data, zlp, taken };
    for ([_]Case{ .data, .zlp, .taken }) |case| {
        var dev = pma_test_device(InPlaceDevice);
        var probe: t.Probe = .{};
        try pd_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const in_ep = probe.bulk().in;
        switch (case) {
            .data, .taken => {
                try std.testing.expectEqual(3, serial.write("old"));
                try std.testing.expect(serial.flush());
            },
            .zlp => {
                // A full packet the host took: its completion arms the terminating ZLP.
                try std.testing.expectEqual(64, serial.write(&@as([64]u8, @splat('x'))));
                try pd_in_done(in_ep);
                dev.poll(false, &probe);
                try std.testing.expectEqual(0, Btable.get_tx_count(in_ep));
            },
        }
        try std.testing.expectEqual(Stat.valid, pd_stat(in_ep, .tx));
        // The host takes the packet, and its CTR_TX is co-latched with the SETUP: the poll
        // serves EP0 first.
        if (case == .taken) try pd_in_done(in_ep);
        try std.testing.expect(dev.st(@fromBackingInt(in_ep), .in).tx_busy);

        usb_detach.test_now_us = 1000;
        const buffers = probe.buffers;
        pd_setup_only(&dev, &probe, t.line_state(false));
        try pd_expect_stopped(&dev);
        try std.testing.expect(probe.serial() == null);

        // The old packet's completion is never served: the forced reset disabled the
        // endpoint, and the fresh init rebuilds it.
        dev.poll(false, &probe);
        usb_detach.test_now_us = 1000 + usb_detach.pma_hold_us + 1;
        dev.poll(false, &probe);
        try std.testing.expectEqual(buffers, probe.buffers);
        try std.testing.expect(test_usb.attached);
        try std.testing.expect(dev.interface.live());
    }
}

test "USBD in place: a DTR fall with a reported data or ZLP OUT unread rearms it at the same toggle" {
    const t = usb_detach.testing;
    for ([_][]const u8{ "old out", "" }) |old| {
        var dev = pma_test_device(InPlaceDevice);
        var probe: t.Probe = .{};
        try pd_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const out_ep = probe.bulk().out;
        try pd_out(out_ep, old);
        dev.poll(false, &probe);
        try std.testing.expectEqual(Stat.nak, pd_stat(out_ep, .rx));
        try std.testing.expect(!dev.st(@fromBackingInt(out_ep), .out).rx_armed);
        const toggle = test_usb.epr[out_ep] & Epr.dtog_rx;

        test_usb.data_epr_writes = 0;
        pd_setup(&dev, &probe, t.line_state(false));
        try pd_expect_attached(&dev);
        try std.testing.expectEqual(t.Phase.closed, serial.session().phase);
        // One listen, at the toggle the reported packet left.
        try std.testing.expectEqual(1, test_usb.data_epr_writes);
        try std.testing.expectEqual(Stat.valid, pd_stat(out_ep, .rx));
        try std.testing.expectEqual(toggle, test_usb.epr[out_ep] & Epr.dtog_rx);
        try std.testing.expect(dev.st(@fromBackingInt(out_ep), .out).rx_armed);
        try std.testing.expectEqual(0, dev.st(@fromBackingInt(out_ep), .out).rx_last_len);

        // A later OUT in Closed is drained, and the endpoint listens again.
        const buffers = probe.buffers;
        try pd_out(out_ep, "late");
        dev.poll(false, &probe);
        try std.testing.expectEqual(buffers + 1, probe.buffers);
        try std.testing.expectEqual(Stat.valid, pd_stat(out_ep, .rx));

        // The next session reads only its own data.
        pd_setup(&dev, &probe, t.line_state(true));
        try pd_expect_attached(&dev);
        try pd_out(out_ep, "new");
        dev.poll(false, &probe);
        var rx: [64]u8 = undefined;
        var n = serial.read(&rx);
        n += serial.read(rx[n..]);
        try std.testing.expectEqualStrings("new", rx[0..n]);
    }
}

test "USBD in place: an old OUT latched at a rise from Closed is scrubbed, and the next is delivered once" {
    const t = usb_detach.testing;
    for ([_]bool{ false, true }) |moved| {
        var dev = pma_test_device(InPlaceDevice);
        var probe: t.Probe = .{};
        try pd_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const out_ep = probe.bulk().out;
        pd_setup(&dev, &probe, t.line_state(false));
        try std.testing.expectEqual(Stat.valid, pd_stat(out_ep, .rx));
        const toggle = test_usb.epr[out_ep] & Epr.dtog_rx;

        // The old OUT's CTR_RX is latched when the rise's SETUP is served, in the EPR or
        // moved by the gate service into the pending set.
        try pd_out(out_ep, "old");
        const advanced = test_usb.epr[out_ep] & Epr.dtog_rx;
        try std.testing.expect(advanced != toggle);
        if (moved) {
            test_usb.epr[out_ep] &= ~Epr.ctr_rx;
            pending_add(.rx, out_ep);
        }
        const buffers = probe.buffers;
        test_usb.data_epr_writes = 0;
        pd_setup(&dev, &probe, t.line_state(true));
        try pd_expect_attached(&dev);
        try std.testing.expectEqual(t.Phase.open, serial.session().phase);
        // The CTR_RX clear and the arm.
        try std.testing.expectEqual(2, test_usb.data_epr_writes);
        try std.testing.expectEqual(0, test_usb.epr[out_ep] & Epr.ctr_rx);
        try std.testing.expect(!pending_has(.rx, out_ep));
        try std.testing.expectEqual(Stat.valid, pd_stat(out_ep, .rx));
        try std.testing.expectEqual(advanced, test_usb.epr[out_ep] & Epr.dtog_rx);
        try std.testing.expectEqual(buffers, probe.buffers);
        try std.testing.expectEqual(0, serial.available());

        try pd_out(out_ep, "new");
        dev.poll(false, &probe);
        try std.testing.expectEqual(buffers + 1, probe.buffers);
        var rx: [64]u8 = undefined;
        var n = serial.read(&rx);
        n += serial.read(rx[n..]);
        try std.testing.expectEqualStrings("new", rx[0..n]);
        try std.testing.expectEqual(0, serial.read(&rx));
    }
}

/// The read of ISTR, counted from the fall's SETUP callback, after which a bus reset
/// latches.
var pd_reset_read: u32 = 0;

fn pd_arm_reset_read() void {
    test_usb.on_istr_read = .{ .nth = pd_reset_read, .action = pd_latch_reset };
}

test "USBD in place: a bus reset at either retirement returns Unavailable and writes nothing after it" {
    const t = usb_detach.testing;
    const Case = struct {
        /// The reported OUT the fall finds unread, which makes the OUT call arm.
        reported_out: bool,
        /// Reads of ISTR from the SETUP callback, the latch following the last: core's
        /// currentness check, then the OUT call's entry read, the read after its arm
        /// when it arms, and the IN call's.
        nth: u32,
        writes: u32,
    };
    for ([_]Case{
        .{ .reported_out = false, .nth = 1, .writes = 0 }, // OUT entry
        .{ .reported_out = true, .nth = 2, .writes = 1 }, // after the OUT arm
        .{ .reported_out = false, .nth = 2, .writes = 0 }, // IN entry
    }) |case| {
        var dev = pma_test_device(InPlaceDevice);
        var probe: t.Probe = .{};
        try pd_open_in_place(&dev, &probe);
        const serial = probe.serial().?;
        const in_ep = probe.bulk().in;
        if (case.reported_out) {
            try pd_out(probe.bulk().out, "old");
            dev.poll(false, &probe);
        }
        const in_before = test_usb.epr[in_ep];

        pd_reset_read = case.nth;
        probe.before_setup = pd_arm_reset_read;
        test_usb.data_epr_writes = 0;
        pd_setup_only(&dev, &probe, t.line_state(false));
        probe.before_setup = null;
        try std.testing.expect(test_usb.on_istr_read == null);
        try std.testing.expectEqual(usb.DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
        try std.testing.expectEqual(t.Phase.fault, serial.session().phase);
        try std.testing.expectEqual(case.writes, test_usb.data_epr_writes);
        try std.testing.expectEqual(in_before, test_usb.epr[in_ep]);
        try std.testing.expect(dev.detached == null);

        // The next poll's reset branch retires the runtime.
        const resets = probe.resets;
        dev.poll(false, &probe);
        try std.testing.expectEqual(resets + 1, probe.resets);
        try std.testing.expect(probe.serial() == null);
        try pd_expect_attached(&dev);
    }

    // The OUT call reads the latch after its arm and after its scrub, not only the IN
    // call after it.
    for ([_]bool{ false, true }) |scrub| {
        var dev = pma_test_device(InPlaceDevice);
        var probe: t.Probe = .{};
        try pd_open_in_place(&dev, &probe);
        const out_ep = probe.bulk().out;
        try pd_out(out_ep, "old");
        if (!scrub) dev.poll(false, &probe);
        test_usb.on_istr_read = .{ .nth = 1, .action = pd_latch_reset };
        try std.testing.expectError(error.Unavailable, dev.interface.ep_retire(.out(@fromBackingInt(out_ep)), 64));
        try std.testing.expectEqual(Stat.valid, pd_stat(out_ep, .rx));
        try std.testing.expectEqual(0, test_usb.epr[out_ep] & Epr.ctr_rx);
    }
}

test "USBD in place: a rise from Closed after writes while Closed does not detach" {
    const t = usb_detach.testing;
    var dev = pma_test_device(InPlaceDevice);
    var probe: t.Probe = .{};
    try pd_open_in_place(&dev, &probe);
    const serial = probe.serial().?;
    const in_ep = probe.bulk().in;
    pd_setup(&dev, &probe, t.line_state(false));
    try std.testing.expectEqual(7, serial.write("dropped"));
    try std.testing.expect(serial.flush());
    try std.testing.expect(!dev.st(@fromBackingInt(in_ep), .in).tx_busy);

    pd_setup(&dev, &probe, t.line_state(true));
    try pd_expect_attached(&dev);
    try std.testing.expectEqual(t.Phase.open, serial.session().phase);
    try std.testing.expectEqual(5, serial.write("fresh"));
    try std.testing.expect(serial.flush());
    try std.testing.expectEqual(5, Btable.get_tx_count(in_ep));
    var tx: [5]u8 = undefined;
    Pma.read_bytes(test_usb.pma[Btable.tx_addr_offset(in_ep) / 2], &tx, tx.len);
    try std.testing.expectEqualStrings("fresh", &tx);
}

test "USBD without the in-place selection detaches at the first retirement of an idle fall" {
    const t = usb_detach.testing;
    const Device = Polled(.{}, .{ .retire_in_place = false });
    var dev = pma_test_device(Device);
    var probe: t.Probe = .{};
    pd_enumerate(&dev, &probe);
    pd_setup(&dev, &probe, t.line_state(true));
    try std.testing.expect(dev.st(@fromBackingInt(probe.bulk().out), .out).rx_armed);

    // Stopped before any endpoint write: the forced reset alone disables the endpoints.
    test_usb.data_epr_writes = 0;
    pd_setup_only(&dev, &probe, t.line_state(false));
    try pd_expect_stopped(&dev);
    try std.testing.expectEqual(0, test_usb.data_epr_writes);
}

test "USBD in place: a fall of one CDC function leaves the other's armed IN untouched" {
    const t = usb_detach.testing;
    var dev = pma_test_device(InPlaceDevice);
    var probe: t.TwoProbe = .{};
    pd_enumerate(&dev, &probe);
    const a = t.bulk_of(probe.function("serial").?);
    const b = t.bulk_of(probe.function("second").?);
    pd_setup(&dev, &probe, t.line_state_at(a.interface, true));
    pd_setup(&dev, &probe, t.line_state_at(b.interface, true));
    const second = probe.function("second").?;
    try std.testing.expectEqual(3, second.write("B's"));
    try std.testing.expect(second.flush());
    const b_in = test_usb.epr[b.in];
    try std.testing.expectEqual(Stat.valid, stat_of(b_in, .tx));

    test_usb.data_epr_writes = 0;
    pd_setup(&dev, &probe, t.line_state_at(a.interface, false));
    try pd_expect_attached(&dev);
    try std.testing.expectEqual(0, test_usb.data_epr_writes);
    try std.testing.expectEqual(t.Phase.closed, probe.function("serial").?.session().phase);
    try std.testing.expectEqual(t.Phase.open, second.session().phase);
    try std.testing.expectEqual(b_in, test_usb.epr[b.in]);
    try std.testing.expectEqual(3, Btable.get_tx_count(b.in));
    try std.testing.expect(dev.st(@fromBackingInt(b.in), .in).tx_busy);
}

test "USBD in place: a touch closed in place and a close with output in flight are both counted" {
    const t = usb_detach.testing;
    var dev = pma_test_device(InPlaceDevice);
    var probe: t.Probe = .{};
    try pd_open_in_place(&dev, &probe);
    try pd_set_bit_rate(&dev, &probe, usb.drivers.CDC.touch_bit_rate);

    pd_setup(&dev, &probe, t.line_state(false));
    try pd_expect_attached(&dev);
    const serial = probe.serial().?;
    try std.testing.expectEqual(usb.drivers.CDC.Closes{ .count = 1, .touches = 1 }, serial.closes());

    pd_setup(&dev, &probe, t.line_state(true));
    try std.testing.expectEqual(3, serial.write("out"));
    try std.testing.expect(serial.flush());
    usb_detach.test_now_us = 1000;
    pd_setup_only(&dev, &probe, t.line_state(false));
    try pd_expect_stopped(&dev);

    usb_detach.test_now_us = 1000 + usb_detach.pma_hold_us + 1;
    dev.poll(false, &probe);
    pd_enumerate(&dev, &probe);
    try std.testing.expectEqual(usb.drivers.CDC.Closes{ .count = 2, .touches = 2 }, probe.serial().?.closes());
}
