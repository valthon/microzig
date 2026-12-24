//! The PFIC vectors that USBD and CAN1 share on CH32V20x and CH32V30x (RM v2.5 §9.3): 35 is
//! USB_HP or CAN1_TX, 36 USB_LP or CAN1_RX0. This file holds a service slot for each, owns the
//! PFIC enable of both lines, and masks CAN1 at its source on them ("Merged-stage gate
//! installation" in docs/design/usb-device.md; "Shared vectors" in ch32v-peripherals.md).
const std = @import("std");
const microzig = @import("microzig");
const is_test = @import("builtin").is_test;

pub const Service = *const fn () void;

pub const Slot = enum(u1) { usbd, can1 };

/// The two shared PFIC lines.
pub const Line = enum(u1) {
    /// 35: USB_HP (isochronous and double-buffered bulk completions, RM v2.5 §21.2.1) or
    /// CAN1_TX.
    usb_hp_can1_tx,
    /// 36: USB_LP (every USBD event, §21.2.1) or CAN1_RX0.
    usb_lp_can1_rx0,
};

const lines = [_]Line{ .usb_hp_can1_tx, .usb_lp_can1_rx0 };

/// The lines a slot raises: USBD's service needs USB_LP alone; CAN1 raises both.
fn uses(slot: Slot, line: Line) bool {
    return slot == .can1 or line == .usb_lp_can1_rx0;
}

var services: [2]?Service = .{ null, null };
/// CAN1's source is masked: its INTENR reads 0 and `dispatch` skips its service.
var can1_masked = false;
/// The INTENR value CAN1 asked for last, written through `can1_intenr` alone.
var can1_saved: u32 = 0;

/// Sets a slot's service and enables the lines it uses. The service is exported into
/// `.ch32v_r0wait_roots` as `ch32v_irq_share_root_<slot>`, a root of the USBD placement check
/// ("Merged-stage code placement" in docs/design/usb-device.md): `attach` and `detach` are
/// the only writers of the table `dispatch` calls through, so every service it can call is in
/// that section. A second, different service on the same slot in one image is a duplicate
/// symbol. Host tests, which attach several services to one slot, leave the export out.
pub fn attach(comptime slot: Slot, comptime new: Service) void {
    if (comptime !is_test) {
        comptime {
            @export(&Root(new).word, .{ .name = "ch32v_irq_share_root_" ++ @tagName(slot) });
        }
    }
    const cs = CriticalSection.enter();
    defer cs.leave();
    services[@backingInt(slot)] = new;
    for (lines) |line| {
        if (uses(slot, line)) pfic.enable(line);
    }
}

/// One word of the roots section: a service's address.
fn Root(comptime s: Service) type {
    return struct {
        // A function pointer type with the default calling convention cannot be exported.
        const word: *const anyopaque linksection(".ch32v_r0wait_roots") = @ptrCast(s);
    };
}

/// Clears a slot's service, and disables a line only when no attached slot uses it. A CAN1
/// detach also forgets its saved INTENR and its masked flag: its register is 0 by then.
pub fn detach(slot: Slot) void {
    const cs = CriticalSection.enter();
    defer cs.leave();
    services[@backingInt(slot)] = null;
    if (slot == .can1) {
        can1_masked = false;
        can1_saved = 0;
    }
    for (lines) |line| {
        if (!uses(slot, line)) continue;
        const used = (services[0] != null and uses(.usbd, line)) or
            (services[1] != null and uses(.can1, line));
        if (!used) pfic.disable(line);
    }
}

pub fn attached(slot: Slot) bool {
    return services[@backingInt(slot)] != null;
}

/// A slot's service, for a vector the slot's owner does not share (CAN1_RX1, CAN1_SCE).
pub fn service(slot: Slot) ?Service {
    return services[@backingInt(slot)];
}

/// The HAL's handler on both shared vectors, which runs `dispatch`.
pub fn handler() callconv(if (is_test) .auto else microzig.cpu.riscv_calling_convention) void {
    dispatch();
}

/// What both shared vectors run: the USBD service first, which carries the EP0 gate's
/// deadline, then CAN1's unless its source is masked, then the application hook. An
/// application's own handler on vector 36 calls it (`usbd_vector_from_application`).
/// `noinline`, so that its indirect calls stay in the function the placement check lists
/// with its target set, the roots section, and do not move into a handler.
pub noinline fn dispatch() void {
    if (services[@backingInt(Slot.usbd)]) |run| run();
    if (!can1_masked) {
        if (services[@backingInt(Slot.can1)]) |run| run();
    }
    if (is_test) {
        testing.dispatches += 1;
        if (testing.hook) |hook| hook();
    } else if (microzig.options.hal.usbd_interrupt_hook) |hook| hook();
}

/// CAN1's source masking on 35 and 36, and its INTENR accessor. `reg` is CAN1's INTENR
/// (anything with `raw` and `write_raw`). Each call runs whole in the global critical
/// section, so `dispatch` never sees the register, the saved copy and the flag disagree.
pub const can1_intenr = struct {
    /// Saves INTENR, writes it 0 and marks CAN1's slot masked. Idempotent.
    pub fn mask(reg: anytype) void {
        const cs = CriticalSection.enter();
        defer cs.leave();
        if (can1_masked) return;
        can1_saved = reg.raw;
        reg.write_raw(0);
        can1_masked = true;
    }

    /// Restores the saved INTENR and clears the masked flag. Idempotent.
    pub fn unmask(reg: anytype) void {
        const cs = CriticalSection.enter();
        defer cs.leave();
        if (!can1_masked) return;
        reg.write_raw(can1_saved);
        can1_masked = false;
    }

    /// Writes the whole register: the saved copy always, the register only while unmasked.
    pub fn write(reg: anytype, raw: u32) void {
        const cs = CriticalSection.enter();
        defer cs.leave();
        can1_saved = raw;
        if (!can1_masked) reg.write_raw(raw);
    }

    /// A read-modify-write of the saved copy, published as `write` publishes it.
    pub fn update(reg: anytype, set: u32, clear: u32) void {
        const cs = CriticalSection.enter();
        defer cs.leave();
        can1_saved = (can1_saved & ~clear) | set;
        if (!can1_masked) reg.write_raw(can1_saved);
    }

    pub fn masked() bool {
        return can1_masked;
    }
};

/// The vectors whose PFIC enable and pending bits CAN1 writes itself: its own, never 35 and
/// 36, whose enable `attach` and `detach` own and whose pending bit may be a USBD request.
pub fn can1_own_vector(comptime name: []const u8) bool {
    return !std.mem.eql(u8, name, "USB_HP_CAN1_TX") and !std.mem.eql(u8, name, "USB_LP_CAN1_RX0");
}

/// What an image uses on the shared lines: `ch32v_usbd` and `ch32v_can` in its root.
pub const Owners = struct { usbd: bool, can1: bool };

/// Whether `hal.default_interrupts` installs `handler` on 35 and 36.
pub fn supplies_default(owners: Owners) bool {
    return owners.usbd or owners.can1;
}

pub const Verdict = enum {
    accept,
    /// The generic rule for a HAL interrupt: `overwrite_hal_interrupts` admits it.
    needs_overwrite,
    /// The USBD rule on vector 36: only `usbd_vector_from_application` admits it.
    needs_from_application,
};

/// The rule for an application's handler on a shared line.
pub fn handler_verdict(owners: Owners, line: Line, overwrite: bool, from_application: bool) Verdict {
    if (owners.usbd and line == .usb_lp_can1_rx0)
        return if (from_application) .accept else .needs_from_application;
    if (supplies_default(owners) and !overwrite) return .needs_overwrite;
    return .accept;
}

pub const usbd_vector_message =
    \\Interrupt USB_LP_CAN1_RX0 runs the USBD EP0 gate service in an image that declares ch32v_usbd.
    \\Set "usbd_interrupt_hook" in "microzig_options.hal" to run code from it, or set
    \\"usbd_vector_from_application" there if this handler calls irq_share.dispatch().
    \\
;

const CriticalSection = if (is_test) struct {
    fn enter() @This() {
        testing.enter();
        return .{};
    }
    fn leave(_: @This()) void {
        testing.leave();
    }
} else struct {
    inner: microzig.interrupt.CriticalSection,
    fn enter() @This() {
        const cs = microzig.interrupt.enter_critical_section();
        asm volatile ("" ::: .{ .memory = true });
        return .{ .inner = cs };
    }
    fn leave(self: @This()) void {
        asm volatile ("" ::: .{ .memory = true });
        self.inner.leave();
    }
};

const pfic = if (is_test) struct {
    fn enable(line: Line) void {
        testing.enabled[@backingInt(line)] = true;
    }
    fn disable(line: Line) void {
        testing.enabled[@backingInt(line)] = false;
    }
} else struct {
    const irq = microzig.cpu.interrupt;
    fn enable(line: Line) void {
        switch (line) {
            .usb_hp_can1_tx => irq.enable(.USB_HP_CAN1_TX),
            .usb_lp_can1_rx0 => irq.enable(.USB_LP_CAN1_RX0),
        }
    }
    fn disable(line: Line) void {
        switch (line) {
            .usb_hp_can1_tx => irq.disable(.USB_HP_CAN1_TX),
            .usb_lp_can1_rx0 => irq.disable(.USB_LP_CAN1_RX0),
        }
    }
};

/// The host model of the PFIC behind the shared lines, for the port's tests: an enable and a
/// pending bit per line, and a request that waits while a critical section masks it, as a
/// masked interrupt does.
pub const testing = if (is_test) struct {
    pub var enabled: [2]bool = .{ false, false };
    pub var pending: [2]bool = .{ false, false };
    /// Holds every request off until `release` (a late service).
    pub var held = false;
    pub var depth: u32 = 0;
    pub var dispatches: usize = 0;
    pub var hook: ?*const fn () void = null;
    /// Critical sections that another register model counts in place of `depth`. Its leave
    /// at depth zero calls `run_pending`.
    pub var cs_hooks: ?struct {
        enter: *const fn () void,
        leave: *const fn () void,
        depth: *const fn () u32,
    } = null;
    /// Runs after each dispatch: a level-sensitive source raises its line again here.
    pub var after_dispatch: ?*const fn () void = null;
    /// Request runs cut off because the line kept coming back.
    pub var storms: usize = 0;
    /// A dispatch is running: a request raised inside it waits for its return, as a request
    /// at the same priority does.
    var in_dispatch = false;

    pub fn reset() void {
        services = .{ null, null };
        can1_masked = false;
        can1_saved = 0;
        enabled = .{ false, false };
        pending = .{ false, false };
        held = false;
        depth = 0;
        dispatches = 0;
        hook = null;
        cs_hooks = null;
        after_dispatch = null;
        storms = 0;
        in_dispatch = false;
    }

    pub fn enter() void {
        if (cs_hooks) |hooks| hooks.enter() else depth += 1;
    }

    pub fn leave() void {
        if (cs_hooks) |hooks| hooks.leave() else {
            depth -= 1;
            if (depth == 0) run_pending();
        }
    }

    fn masked() bool {
        return if (cs_hooks) |hooks| hooks.depth() > 0 else depth > 0;
    }

    /// The source raises `line`: taken now if it is enabled, unmasked and not held.
    pub fn raise(line: Line) void {
        pending[@backingInt(line)] = true;
        run_pending();
    }

    /// Takes every pending, enabled request while nothing masks or holds it.
    pub fn run_pending() void {
        var rounds: usize = 0;
        if (in_dispatch) return;
        while (!held and !masked()) {
            const line: Line = if (pending[1] and enabled[1])
                .usb_lp_can1_rx0
            else if (pending[0] and enabled[0])
                .usb_hp_can1_tx
            else
                return;
            pending[@backingInt(line)] = false;
            rounds += 1;
            if (rounds > 8) {
                storms += 1;
                return;
            }
            in_dispatch = true;
            dispatch();
            in_dispatch = false;
            if (after_dispatch) |again| again();
        }
    }

    /// Ends `held` and takes what is pending.
    pub fn release() void {
        held = false;
        run_pending();
    }
} else struct {};

/// CAN1's INTENR as the stand-in tests drive it.
const TestIntenr = struct {
    raw: u32 = 0,
    fn write_raw(self: *@This(), value: u32) void {
        self.raw = value;
    }
};

/// An INTENR whose every write raises line 36, as a CAN1 source that is already pending
/// does when the write enables it: the request lands between the register write and the
/// flag store unless the critical section holds it.
const RaisingIntenr = struct {
    raw: u32 = 0,
    fn write_raw(self: *@This(), value: u32) void {
        self.raw = value;
        testing.raise(.usb_lp_can1_rx0);
    }
};

var test_order: [16]u8 = undefined;
var test_order_len: usize = 0;

fn test_record(tag: u8) void {
    if (test_order_len < test_order.len) {
        test_order[test_order_len] = tag;
        test_order_len += 1;
    }
}

fn test_usbd_service() void {
    test_record('u');
}

fn test_can1_service() void {
    test_record('c');
}

fn test_hook() void {
    test_record('h');
}

fn test_reset() void {
    testing.reset();
    test_order_len = 0;
}

fn test_ran() []const u8 {
    return test_order[0..test_order_len];
}

test "irq_share dispatches USBD, then CAN1 unless masked, then the hook" {
    test_reset();
    testing.hook = test_hook;
    attach(.usbd, test_usbd_service);
    attach(.can1, test_can1_service);
    var intenr: TestIntenr = .{};
    dispatch();
    try std.testing.expectEqualStrings("uch", test_ran());
    can1_intenr.mask(&intenr);
    dispatch();
    try std.testing.expectEqualStrings("uchuh", test_ran());
    can1_intenr.unmask(&intenr);
    detach(.usbd);
    dispatch();
    try std.testing.expectEqualStrings("uchuhch", test_ran());
}

test "irq_share enables the lines a slot uses and disables a line no attached slot uses" {
    test_reset();
    attach(.usbd, test_usbd_service);
    try std.testing.expectEqual([2]bool{ false, true }, testing.enabled);
    attach(.can1, test_can1_service);
    try std.testing.expectEqual([2]bool{ true, true }, testing.enabled);
    // USBD's detach leaves both lines to CAN1.
    detach(.usbd);
    try std.testing.expectEqual([2]bool{ true, true }, testing.enabled);
    attach(.usbd, test_usbd_service);
    // CAN1's detach leaves line 36 to USBD.
    detach(.can1);
    try std.testing.expectEqual([2]bool{ false, true }, testing.enabled);
    detach(.usbd);
    try std.testing.expectEqual([2]bool{ false, false }, testing.enabled);
}

test "CAN1 INTENR accessor holds writes in the saved copy while masked" {
    test_reset();
    var intenr: TestIntenr = .{};
    can1_intenr.write(&intenr, 0x0003_8F7F);
    try std.testing.expectEqual(0x0003_8F7F, intenr.raw);
    can1_intenr.mask(&intenr);
    try std.testing.expect(can1_intenr.masked());
    try std.testing.expectEqual(0, intenr.raw);
    // A whole-register write and a read-modify-write while masked reach only the copy.
    can1_intenr.write(&intenr, 0x0003_8F7F);
    can1_intenr.update(&intenr, 0, 0x2);
    try std.testing.expectEqual(0, intenr.raw);
    // The restore publishes them; it does not undo them.
    can1_intenr.unmask(&intenr);
    try std.testing.expect(!can1_intenr.masked());
    try std.testing.expectEqual(0x0003_8F7D, intenr.raw);
    // A read-modify-write while unmasked reads the copy and reaches the register.
    can1_intenr.update(&intenr, 0x12, 0);
    try std.testing.expectEqual(0x0003_8F7F, intenr.raw);
    // Mask and unmask are idempotent.
    can1_intenr.unmask(&intenr);
    try std.testing.expectEqual(0x0003_8F7F, intenr.raw);
    can1_intenr.mask(&intenr);
    can1_intenr.mask(&intenr);
    try std.testing.expectEqual(0, intenr.raw);
    can1_intenr.unmask(&intenr);
    try std.testing.expectEqual(0x0003_8F7F, intenr.raw);
}

test "CAN1 detach that ends masked leaves INTENR 0, its slot empty and line 36 to USBD" {
    test_reset();
    var intenr: TestIntenr = .{};
    attach(.usbd, test_usbd_service);
    attach(.can1, test_can1_service);
    can1_intenr.write(&intenr, 0x7F);
    can1_intenr.mask(&intenr);
    can1_intenr.write(&intenr, 0);
    detach(.can1);
    try std.testing.expectEqual(0, intenr.raw);
    try std.testing.expect(!attached(.can1));
    try std.testing.expect(!can1_intenr.masked());
    try std.testing.expect(testing.enabled[@backingInt(Line.usb_lp_can1_rx0)]);
    testing.raise(.usb_lp_can1_rx0);
    try std.testing.expectEqualStrings("u", test_ran());
}

test "CAN1 mask transitions run whole inside the critical section" {
    test_reset();
    attach(.usbd, test_usbd_service);
    attach(.can1, test_can1_service);
    var intenr: TestIntenr = .{};
    can1_intenr.write(&intenr, 0x7F);
    // A request raised while a transition holds the critical section is taken after it.
    testing.enter();
    testing.raise(.usb_lp_can1_rx0);
    can1_intenr.mask(&intenr);
    try std.testing.expectEqualStrings("", test_ran());
    testing.leave();
    try std.testing.expectEqualStrings("u", test_ran());
    // A CAN1 request pending at the mask reaches `dispatch`, which skips CAN1's service.
    testing.raise(.usb_hp_can1_tx);
    try std.testing.expectEqualStrings("uu", test_ran());
    testing.enter();
    testing.raise(.usb_lp_can1_rx0);
    can1_intenr.unmask(&intenr);
    try std.testing.expectEqualStrings("uu", test_ran());
    testing.leave();
    try std.testing.expectEqualStrings("uuuc", test_ran());
    try std.testing.expectEqual(0x7F, intenr.raw);
}

test "CAN1 mask transitions hold a request their own register write raises" {
    test_reset();
    attach(.usbd, test_usbd_service);
    attach(.can1, test_can1_service);
    var intenr: RaisingIntenr = .{};
    can1_intenr.write(&intenr, 0x7F);
    try std.testing.expectEqualStrings("uc", test_ran());
    // The request the mask's write raises is taken after the flag says masked.
    can1_intenr.mask(&intenr);
    try std.testing.expectEqualStrings("ucu", test_ran());
    // The request the unmask's write raises is taken after the flag says unmasked.
    can1_intenr.unmask(&intenr);
    try std.testing.expectEqualStrings("ucuuc", test_ran());
    try std.testing.expectEqual(0x7F, intenr.raw);
}

test "CAN1 keeps the PFIC for its own vectors only" {
    try std.testing.expect(!can1_own_vector("USB_HP_CAN1_TX"));
    try std.testing.expect(!can1_own_vector("USB_LP_CAN1_RX0"));
    try std.testing.expect(can1_own_vector("CAN1_RX1"));
    try std.testing.expect(can1_own_vector("CAN1_SCE"));
}

test "USBD vector 36 owner rule" {
    const lp = Line.usb_lp_can1_rx0;
    const hp = Line.usb_hp_can1_tx;
    // With ch32v_usbd, with or without CAN1: the dispatcher is the default on 35 and 36, and
    // an application handler on 36 needs usbd_vector_from_application, overwrite or not.
    for ([_]bool{ false, true }) |can1| {
        const owners: Owners = .{ .usbd = true, .can1 = can1 };
        try std.testing.expect(supplies_default(owners));
        try std.testing.expectEqual(Verdict.needs_from_application, handler_verdict(owners, lp, false, false));
        try std.testing.expectEqual(Verdict.needs_from_application, handler_verdict(owners, lp, true, false));
        try std.testing.expectEqual(Verdict.accept, handler_verdict(owners, lp, false, true));
        try std.testing.expectEqual(Verdict.accept, handler_verdict(owners, lp, true, true));
        try std.testing.expectEqual(Verdict.needs_overwrite, handler_verdict(owners, hp, false, false));
        try std.testing.expectEqual(Verdict.accept, handler_verdict(owners, hp, true, false));
    }
    // CAN1 without ch32v_usbd: today's rule.
    const can_only: Owners = .{ .usbd = false, .can1 = true };
    try std.testing.expect(supplies_default(can_only));
    for ([_]Line{ hp, lp }) |line| {
        try std.testing.expectEqual(Verdict.needs_overwrite, handler_verdict(can_only, line, false, false));
        try std.testing.expectEqual(Verdict.accept, handler_verdict(can_only, line, true, false));
    }
    // Neither: no default, and an application handler needs nothing.
    const neither: Owners = .{ .usbd = false, .can1 = false };
    try std.testing.expect(!supplies_default(neither));
    for ([_]Line{ hp, lp }) |line| {
        try std.testing.expectEqual(Verdict.accept, handler_verdict(neither, line, false, false));
    }
}
