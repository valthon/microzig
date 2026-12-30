//! Host register boundary for USB HAL regression tests. No target MMIO is accessed.
pub const options = .{ .hal = .{ .ble = false, .usb_track_dtr = true } };

pub const core = struct {
    pub const usb = @import("usb").core.usb;
};
pub const mmio = @import("usb").mmio;
pub const hal = struct {
    pub const compatibility = struct {
        pub const chip = .nrf52833;
    };
    pub const time = struct {
        pub fn get_rtc_ticks() u24 {
            return testing_io.rtc_ticks;
        }
    };
};
/// The masked section of `hal/usbd.zig`'s EP0 actions. `testing_io.masked` tells a test
/// whether the port holds it; sections do not nest.
pub const interrupt = struct {
    pub const Section = struct {
        pub fn leave(_: Section) void {
            if (!testing_io.masked) @panic("left a critical section that was not entered");
            testing_io.masked = false;
        }
    };
    pub fn critical_sections(comptime _: anytype) type {
        return struct {
            pub fn enter_critical_section() Section {
                if (testing_io.masked) @panic("critical sections do not nest here");
                testing_io.masked = true;
                testing_io.sections += 1;
                return .{};
            }
        };
    }
};
pub const cpu = struct {
    pub fn executing_isr() bool {
        return testing_io.in_isr;
    }
    pub fn dsb() void {}
    pub fn isb() void {}
    pub const interrupt = struct {
        pub fn is_enabled(_: enum { USBD }) bool {
            return testing_io.irq_enabled;
        }
        pub fn enable(_: enum { USBD }) void {
            testing_io.irq_enabled = true;
        }
        pub fn disable(_: enum { USBD }) void {
            testing_io.irq_enabled = false;
        }
        pub fn set_pending(_: enum { USBD }) void {
            testing_io.irq_pending = true;
        }
        pub fn clear_pending(_: enum { USBD }) void {
            testing_io.irq_pending = false;
        }
    };
};
pub const testing_io = struct {
    pub var out_packet: []const u8 = "";
    pub var in_packet: [64]u8 = undefined;
    pub var in_len: usize = 0;
    pub var in_isr = false;
    pub var dma_ready = false;
    pub var irq_enabled = false;
    pub var irq_pending = false;
    pub var wake_ready = false;
    pub var reset_on_wake = false;
    pub var defer_usbd_disable = false;
    pub var rtc_ticks: u24 = 0;
    pub var force_normal_writes: usize = 0;
    pub var stall_writes: usize = 0;
    pub var toggle_at_stall_write: u32 = 0;
    pub var out_size_at_stall_write: u32 = 0;
    pub var force_normal_writes_at_stall: usize = 0;
    /// A critical section is held, and how many were entered since `reset`.
    pub var masked = false;
    pub var sections: usize = 0;
    /// Writes to TASKS_EP0STALL, and how many of them were made in a critical section.
    pub var ep0_stall_writes: usize = 0;
    pub var ep0_stall_writes_masked: usize = 0;
    /// Writes to TASKS_EP0STALL made while the SETUP registers held SET_ADDRESS (bmRequestType
    /// 0x00, bRequest 5).
    pub var ep0_stall_writes_on_set_address: usize = 0;
    /// The data toggle of each endpoint as DTOGGLE reads it back after a Nop select
    /// (VALUE: 0 not set here, 1 Data0, 2 Data1), indexed by the select's IO bit and EP.
    pub var toggles: [16]u2 = @splat(0);
    /// Writes to DTOGGLE that set a value (Data0 or Data1), not Nop selects.
    pub var toggle_writes: usize = 0;
    /// Writes to EPINEN.
    pub var epinen_writes: usize = 0;
    /// Called on every `write_raw` with the register's address and the value, before the fake
    /// applies it, so a test can place a write in time.
    pub var on_write: ?*const fn (address: usize, value: u32) void = null;
    /// The host's ACK of a packet on an endpoint flips its toggle (USB 2.0, 8.6).
    pub fn flip_toggle(select: u8) void {
        const i = (select >> 4 & 0x8) | (select & 0x7);
        toggles[i] = if (toggles[i] == 2) 1 else 2;
    }
    pub fn reset() void {
        out_packet = "";
        in_len = 0;
        in_isr = false;
        dma_ready = false;
        irq_enabled = false;
        irq_pending = false;
        wake_ready = false;
        reset_on_wake = false;
        defer_usbd_disable = false;
        rtc_ticks = 0;
        force_normal_writes = 0;
        stall_writes = 0;
        toggle_at_stall_write = 0;
        out_size_at_stall_write = 0;
        force_normal_writes_at_stall = 0;
        masked = false;
        sections = 0;
        ep0_stall_writes = 0;
        ep0_stall_writes_masked = 0;
        ep0_stall_writes_on_set_address = 0;
        toggles = @splat(0);
        toggle_writes = 0;
        epinen_writes = 0;
        on_write = null;
        usbd = .{};
        power = .{};
    }
};
const Register = extern struct {
    raw: u32 = 0,
    full_value: usize = 0,
    kind: enum(u8) { normal, lowpower, cause, out_task, in_task, stall, ep0_stall, dtoggle } = .normal,
    pub fn write_raw(self: *Register, value: anytype) void {
        const v: u32 = @truncate(@as(u64, value));
        if (testing_io.on_write) |hook| hook(@intFromPtr(self), v);
        if (self == &usbd.ENABLE and v == 0 and testing_io.defer_usbd_disable) return;
        if (self.kind == .cause) {
            self.raw &= ~v;
            return;
        }
        if (self.kind == .dtoggle) {
            // A Nop select reads back the selected endpoint's toggle; Data0 or Data1 sets it.
            const i = (v >> 4 & 0x8) | (v & 0x7);
            const toggle: u2 = @truncate(v >> 8);
            if (toggle == 0) {
                self.raw = (v & 0xFF) | @as(u32, testing_io.toggles[i]) << 8;
            } else {
                testing_io.toggles[i] = toggle;
                testing_io.toggle_writes += 1;
                self.raw = v;
            }
            return;
        }
        if (self == &usbd.EPINEN) testing_io.epinen_writes += 1;
        self.raw = v;
        self.full_value = @intCast(value);
        if (v == 1 and testing_io.dma_ready) {
            for (0..8) |i| {
                if (self == &usbd.TASKS_STARTEPOUT[i]) {
                    const dst: [*]u8 = @ptrFromInt(usbd.EPOUT[i].PTR.full_value);
                    const len = @min(testing_io.out_packet.len, usbd.EPOUT[i].MAXCNT.raw);
                    @memcpy(dst[0..len], testing_io.out_packet[0..len]);
                    usbd.EVENTS_ENDEPOUT[i].raw = 1;
                }
                if (self == &usbd.TASKS_STARTEPIN[i]) {
                    const src: [*]const u8 = @ptrFromInt(usbd.EPIN[i].PTR.full_value);
                    testing_io.in_len = usbd.EPIN[i].MAXCNT.raw;
                    @memcpy(testing_io.in_packet[0..testing_io.in_len], src[0..testing_io.in_len]);
                    usbd.EVENTS_ENDEPIN[i].raw = 1;
                }
            }
        }
        if (self.kind == .ep0_stall) {
            testing_io.ep0_stall_writes += 1;
            if (testing_io.masked) testing_io.ep0_stall_writes_masked += 1;
            if (usbd.BMREQUESTTYPE.raw == 0 and usbd.BREQUEST.raw == 5) testing_io.ep0_stall_writes_on_set_address += 1;
        }
        if (self.kind == .stall) {
            const ep = v & 0x7;
            const stalled = (v >> 8) & 1;
            testing_io.stall_writes += 1;
            testing_io.toggle_at_stall_write = usbd.DTOGGLE.raw;
            testing_io.out_size_at_stall_write = usbd.SIZE.EPOUT[ep].raw;
            testing_io.force_normal_writes_at_stall = testing_io.force_normal_writes;
            if (v & 0x80 == 0) {
                usbd.HALTED.EPOUT[ep].raw = stalled;
            } else {
                usbd.HALTED.EPIN[ep].raw = stalled;
            }
        }
        if (self.kind == .lowpower and v == 0) {
            testing_io.force_normal_writes += 1;
            if (testing_io.wake_ready) usbd.EVENTCAUSE.raw |= 1 << 10;
            if (testing_io.reset_on_wake) usbd.EVENTS_USBRESET.raw = 1;
        }
    }
    pub fn write(self: *Register, value: anytype) void {
        _ = value;
        self.raw = 0;
    }
};
const Endpoint = extern struct { PTR: Register = .{}, MAXCNT: Register = .{} };
/// Extern, so that `disarm_area` stays at offset 0.
const Usbd = extern struct {
    /// `hal/usbd/errata.zig:disarm_in` writes nrfx's undocumented registers at USBD + 0x800 and
    /// + 0x804. Without this area those writes landed past the end of the mock, in whatever global
    /// followed it (the test allocator's state on Windows).
    disarm_area: [0x808]u8 = @splat(0),
    BMREQUESTTYPE: Register = .{},
    BREQUEST: Register = .{},
    DTOGGLE: Register = .{ .kind = .dtoggle },
    ENABLE: Register = .{},
    EPDATASTATUS: Register = .{ .kind = .cause },
    EPIN: [8]Endpoint = @splat(.{}),
    EPINEN: Register = .{},
    EPOUT: [8]Endpoint = @splat(.{}),
    EPOUTEN: Register = .{},
    EPSTALL: Register = .{ .kind = .stall },
    EPSTATUS: Register = .{},
    EVENTCAUSE: Register = .{ .kind = .cause },
    EVENTS_ENDEPIN: [8]Register = @splat(.{}),
    EVENTS_ENDEPOUT: [8]Register = @splat(.{}),
    EVENTS_EP0DATADONE: Register = .{},
    EVENTS_EP0SETUP: Register = .{},
    EVENTS_EPDATA: Register = .{},
    EVENTS_USBEVENT: Register = .{},
    EVENTS_USBRESET: Register = .{},
    HALTED: extern struct {
        EPIN: [8]Register = @splat(.{}),
        EPOUT: [8]Register = @splat(.{}),
    } = .{},
    LOWPOWER: Register = .{ .kind = .lowpower },
    SHORTS: Register = .{},
    SIZE: extern struct { EPOUT: [8]Register = @splat(.{}) } = .{},
    TASKS_EP0RCVOUT: Register = .{},
    TASKS_EP0STALL: Register = .{ .kind = .ep0_stall },
    TASKS_EP0STATUS: Register = .{},
    TASKS_STARTEPIN: [8]Register = @splat(.{ .kind = .in_task }),
    TASKS_STARTEPOUT: [8]Register = @splat(.{ .kind = .out_task }),
    USBADDR: Register = .{},
    USBPULLUP: Register = .{},
    WINDEXH: Register = .{},
    WINDEXL: Register = .{},
    WLENGTHH: Register = .{},
    WLENGTHL: Register = .{},
    WVALUEH: Register = .{},
    WVALUEL: Register = .{},
};
comptime {
    if (@offsetOf(Usbd, "disarm_area") != 0)
        @compileError("the USBD mock must keep USBD + 0x800 .. + 0x808 inside disarm_area");
}
var usbd: Usbd = .{};
pub const chip = struct {
    pub const peripherals = struct {
        pub const USBD = &usbd;
        pub const POWER = &power;
        pub const CLOCK = &clock;
    };
};
const PowerStatus = struct {
    VBUSDETECT: enum { NoVbus, VbusPresent } = .VbusPresent,
    OUTPUTRDY: enum { Ready, NotReady } = .Ready,

    pub fn read(self: PowerStatus) PowerStatus {
        return self;
    }
};
var power: struct {
    USBREGSTATUS: PowerStatus = .{},
    EVENTS_USBREMOVED: Register = .{},
} = .{};
var clock: struct { HFCLKSTAT: Register = .{} } = .{};
