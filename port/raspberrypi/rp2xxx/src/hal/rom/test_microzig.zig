//! Host MMIO and ROM boundary for RP2xxx USB tests.
pub const core = struct {
    pub const usb = @import("usb-core").core.usb;
};
pub const mmio = @import("usb-core").mmio;
pub const config = .{ .chip_name = "RP2350", .cpu_name = "cortex_m33" };

pub const chip = struct {
    pub const peripherals = struct {
        pub const USB_DPRAM = &dpram;
        pub const USB = &registers;
        pub const SYSINFO = &sysinfo;
    };
};

pub const hal = struct {
    pub const compatibility = struct {
        pub const chip: enum { RP2040, RP2350 } = .RP2350;
    };

    pub const resets = struct {
        var usbctrl_ready = false;

        const Blocks = struct {
            pub fn only(_: enum { usbctrl }) Blocks {
                return .{};
            }
        };

        pub fn reset_done(_: Blocks) bool {
            return usbctrl_ready;
        }

        pub fn reset_block(_: Blocks) void {
            usbctrl_ready = false;
            registers = .{};
        }

        pub fn unreset_block_wait(_: Blocks) void {
            usbctrl_ready = true;
        }
    };

    pub const time = struct {
        pub var detached_ms: u64 = 0;

        pub fn sleep_ms(ms: u64) void {
            if (registers.SIE_CTRL.read().PULLUP_EN == 0) detached_ms += ms;
        }

        pub fn deadline_in_us(_: u64) Deadline {
            return .{};
        }

        pub fn get_time_since_boot() u64 {
            return 0;
        }

        const Deadline = struct {
            pub fn is_reached_by(_: Deadline, _: u64) bool {
                return true;
            }
        };
    };

    pub const rom = struct {
        pub var bootsel: struct { gpio: ?u6, interfaces: u32, active_low: bool = false } = undefined;
        pub var flash_resets: usize = 0;

        pub fn reset_to_usb_boot_with_gpio(gpio: ?u6, interfaces: u32, active_low: bool) void {
            bootsel = .{ .gpio = gpio, .interfaces = interfaces, .active_low = active_low };
        }

        pub fn reset_to_flash() void {
            flash_resets += 1;
        }
    };
};

const RawRegister = mmio.Mmio(packed struct(u32) { value: u32 = 0 });
const BufferControl = mmio.Mmio(packed struct(u32) {
    LENGTH_0: u10 = 0,
    AVAILABLE_0: u1 = 0,
    STALL: u1 = 0,
    PID_0: u1 = 0,
    FULL_0: u1 = 0,
    reserved: u18 = 0,
});
const EndpointControl = mmio.Mmio(packed struct(u32) {
    ENABLE: u1 = 0,
    INTERRUPT_PER_BUFF: u1 = 0,
    ENDPOINT_TYPE: enum(u2) { control, isochronous, bulk, interrupt } = .control,
    BUFFER_ADDRESS: u16 = 0,
    reserved: u12 = 0,
});
const WriteOneToClear = struct {
    raw: u32 = 0,

    pub fn write_raw(self: *@This(), mask: u32) void {
        self.raw &= ~mask;
    }
};

const SieStatus = struct {
    const Bits = packed struct(u32) {
        SETUP_REC: u1 = 0,
        BUS_RESET: u1 = 0,
        reserved: u30 = 0,
    };

    bits: Bits = .{},
    on_read: ?*const fn () void = null,

    pub fn read(self: *@This()) Bits {
        if (self.on_read) |on_read| on_read();
        return self.bits;
    }

    pub fn write(self: *@This(), mask: Bits) void {
        if (mask.SETUP_REC != 0) {
            self.bits.SETUP_REC = 0;
            registers.INTS.modify(.{ .SETUP_REQ = 0 });
        }
        if (mask.BUS_RESET != 0) {
            self.bits.BUS_RESET = 0;
            registers.INTS.modify(.{ .BUS_RESET = 0 });
        }
    }

    pub fn latch(self: *@This(), mask: Bits) void {
        if (mask.SETUP_REC != 0) {
            self.bits.SETUP_REC = 1;
            registers.INTS.modify(.{ .SETUP_REQ = 1 });
        }
        if (mask.BUS_RESET != 0) {
            self.bits.BUS_RESET = 1;
            registers.INTS.modify(.{ .BUS_RESET = 1 });
        }
    }
};

const EndpointAbort = struct {
    raw: u32 = 0,

    pub fn write_raw(self: *@This(), mask: u32) void {
        self.raw = mask;
        registers.EP_ABORT_DONE.raw |= mask;
    }
};

var dpram: extern struct {
    SETUP_PACKET_LOW: RawRegister = .{ .raw = 0 },
    SETUP_PACKET_HIGH: RawRegister = .{ .raw = 0 },
    EP1_IN_CONTROL: EndpointControl = .{ .raw = 0 },
    EP1_OUT_CONTROL: EndpointControl = .{ .raw = 0 },
    other_endpoint_control: [28]EndpointControl = @splat(.{ .raw = 0 }),
    EP0_IN_BUFFER_CONTROL: BufferControl = .{ .raw = 0 },
    EP0_OUT_BUFFER_CONTROL: BufferControl = .{ .raw = 0 },
    EP1_IN_BUFFER_CONTROL: BufferControl = .{ .raw = 0 },
    EP1_OUT_BUFFER_CONTROL: BufferControl = .{ .raw = 0 },
    other_buffer_control: [28]BufferControl = @splat(.{ .raw = 0 }),
    data: [0xf00]u8 = @splat(0),
} align(64) = .{};
var registers: struct {
    ADDR_ENDP: mmio.Mmio(packed struct(u32) { ADDRESS: u7 = 0, reserved: u25 = 0 }) = .{ .raw = 0 },
    INTS: mmio.Mmio(packed struct(u32) {
        SETUP_REQ: u1 = 0,
        BUFF_STATUS: u1 = 0,
        BUS_RESET: u1 = 0,
        reserved: u29 = 0,
    }) = .{ .raw = 0 },
    SIE_STATUS: SieStatus = .{},
    BUFF_STATUS: WriteOneToClear = .{},
    EP_STALL_ARM: RawRegister = .{ .raw = 0 },
    EP_ABORT: EndpointAbort = .{},
    EP_ABORT_DONE: WriteOneToClear = .{},
    USB_MUXING: mmio.Mmio(packed struct(u32) {
        TO_PHY: u1 = 0,
        SOFTCON: u1 = 0,
        reserved: u30 = 0,
    }) = .{ .raw = 0 },
    USB_PWR: mmio.Mmio(packed struct(u32) {
        VBUS_DETECT: u1 = 0,
        VBUS_DETECT_OVERRIDE_EN: u1 = 0,
        reserved: u30 = 0,
    }) = .{ .raw = 0 },
    MAIN_CTRL: mmio.Mmio(packed struct(u32) {
        CONTROLLER_EN: u1 = 0,
        HOST_NDEVICE: u1 = 0,
        PHY_ISO: u1 = 0,
        reserved: u29 = 0,
    }) = .{ .raw = 0 },
    SIE_CTRL: mmio.Mmio(packed struct(u32) {
        PULLUP_EN: u1 = 0,
        PULLDOWN_EN: u1 = 0,
        EP0_INT_1BUF: u1 = 0,
        reserved: u29 = 0,
    }) = .{ .raw = 0 },
    INTE: mmio.Mmio(packed struct(u32) {
        BUFF_STATUS: u1 = 0,
        BUS_RESET: u1 = 0,
        SETUP_REQ: u1 = 0,
        reserved: u29 = 0,
    }) = .{ .raw = 0 },
} = .{};

var sysinfo: struct {
    CHIP_ID: mmio.Mmio(packed struct(u32) {
        REVISION: u4 = 2,
        reserved: u28 = 0,
    }) = .{ .raw = 2 },
    PACKAGE_SEL: mmio.Mmio(packed struct(u32) {
        PACKAGE_SEL: u1 = 0,
        reserved: u31 = 0,
    }) = .{ .raw = 0 },
} = .{};
