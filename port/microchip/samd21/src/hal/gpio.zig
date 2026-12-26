const microzig = @import("microzig");
const pad = @import("gpio_pad.zig");
const port_regs = microzig.chip.peripherals.PORT;
const iobus = microzig.chip.peripherals.PORT_IOBUS;

pub const Pin = struct {
    port: enum(u1) { a, b },
    number: u5,

    pub const Direction = enum { in, out };
    pub const Pull = enum { none, up, down };
    pub const Function = enum(u3) { a, b, c, d, e, f, g, h };

    fn group(pin: Pin) @TypeOf(&port_regs.GROUP[0]) {
        return &port_regs.GROUP[@backingInt(pin.port)];
    }

    fn io_group(pin: Pin) @TypeOf(&iobus.GROUP[0]) {
        return &iobus.GROUP[@backingInt(pin.port)];
    }

    fn mask(pin: Pin) u32 {
        return @as(u32, 1) << pin.number;
    }

    fn affected_by_usb_pad_errata(pin: Pin) bool {
        return pin.port == .a and (pin.number == 24 or pin.number == 25);
    }

    pub fn set_direction(pin: Pin, direction: Direction) void {
        if (direction == .out) pin.change(.output) else pin.change(.input);
    }

    /// Set the latch. On a pulled input the latch selects pull direction.
    /// A low latch on PA24 or PA25 disables the pull.
    pub fn put(pin: Pin, value: u1) void {
        if (value == 0) pin.change(.low) else pin.change(.high);
    }

    /// Toggle the latch, including its pull direction on a pulled input.
    /// A transition to a low latch on PA24 or PA25 disables the pull.
    pub fn toggle(pin: Pin) void {
        pin.change(.toggle);
    }

    fn change(pin: Pin, comptime operation: pad.Change) void {
        if (pin.affected_by_usb_pad_errata()) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (pad.disables_pull(true, operation, pin.group().OUT.raw & pin.mask() != 0))
                pin.group().PINCFG[pin.number].modify(.{ .PULLEN = 0 });
            pin.write_change(operation);
        } else {
            pin.write_change(operation);
        }
    }

    fn write_change(pin: Pin, comptime operation: pad.Change) void {
        const regs = pin.io_group();
        const bits = pin.mask();
        switch (operation) {
            .input => regs.DIRCLR.write_raw(bits),
            .output => regs.DIRSET.write_raw(bits),
            .low => regs.OUTCLR.write_raw(bits),
            .high => regs.OUTSET.write_raw(bits),
            .toggle => regs.OUTTGL.write_raw(bits),
        }
    }

    /// Enable the input buffer before sampling the pad.
    pub fn read(pin: Pin) u1 {
        return @intFromBool(pin.group().IN.raw & pin.mask() != 0);
    }

    /// The pull direction is the output latch, so on an output this changes the level.
    pub fn set_pull(pin: Pin, pull: Pull) error{UnsupportedPull}!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const cfg = &pin.group().PINCFG[pin.number];
        // ER 1.13.3 and 1.13.4.
        if (pin.affected_by_usb_pad_errata() and
            (pull == .down or (pull != .none and
                (cfg.read().PMUXEN != 0 or pin.group().DIR.raw & pin.mask() != 0))))
            return error.UnsupportedPull;
        switch (pull) {
            .none => cfg.modify(.{ .PULLEN = 0 }),
            .up, .down => {
                // DS 23.6.3. The output latch selects pull polarity.
                pin.put(@intFromBool(pull == .up));
                cfg.modify(.{ .PULLEN = 1 });
            },
        }
    }

    pub fn set_drive_strength(pin: Pin, strong: bool) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        pin.group().PINCFG[pin.number].modify(.{ .DRVSTR = @intFromBool(strong) });
    }

    pub fn set_input_enable(pin: Pin, enabled: bool) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const regs = pin.group();
        // ER 1.13.1 requires the entire upper byte to sample on demand.
        if (pin.affected_by_usb_pad_errata() and enabled)
            regs.CTRL.write(.{ .SAMPLING = regs.CTRL.read().SAMPLING & 0x00ff_ffff });
        regs.PINCFG[pin.number].modify(.{ .INEN = @intFromBool(enabled) });
    }

    pub fn set_function(pin: Pin, function: ?Function) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const regs = pin.group();
        const cfg = &regs.PINCFG[pin.number];
        if (function) |func| {
            // ER 1.13.3. Disable the pull before handing off the pad.
            if (pin.affected_by_usb_pad_errata()) cfg.modify(.{ .PULLEN = 0 });
            const mux = &regs.PMUX[pin.number / 2];
            var value = mux.read();
            if (pin.number % 2 == 0)
                value.PMUXE = @fromBackingInt(@as(u4, @backingInt(func)))
            else
                value.PMUXO = @fromBackingInt(@as(u4, @backingInt(func)));
            mux.write(value);
        }
        cfg.modify(.{ .PMUXEN = @intFromBool(function != null) });
    }
};
