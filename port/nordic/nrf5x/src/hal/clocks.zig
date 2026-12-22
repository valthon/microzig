const microzig = @import("microzig");
const CLOCK = microzig.chip.peripherals.CLOCK;

const compatibility = microzig.hal.compatibility;

const version: enum {
    nrf51,
    nrf52,
} = switch (compatibility.chip) {
    .nrf51 => .nrf51,
    .nrf52, .nrf52833, .nrf52840 => .nrf52,
    else => compatibility.unsupported_chip("clocks"),
};

pub const hfxo = struct {
    /// Start the crystal and wait for it. On nRF52, return at once if it
    /// already runs; otherwise clear a stale event first so a start after a
    /// stop waits for the new one.
    pub fn start() void {
        if (microzig.options.hal.ble)
            @compileError("hal.clocks.hfxo.start is unavailable with hal.ble");
        switch (version) {
            .nrf51 => {
                CLOCK.TASKS_HFCLKSTART = 1;
                while (CLOCK.EVENTS_HFCLKSTARTED == 0) {}
            },
            .nrf52 => {
                if (is_running()) return;
                CLOCK.EVENTS_HFCLKSTARTED.write_raw(0);
                CLOCK.TASKS_HFCLKSTART.write_raw(1);
                while (CLOCK.EVENTS_HFCLKSTARTED.raw == 0) {}
            },
        }
    }

    /// nRF52: HFCLKSTAT shows SRC = Xtal (bit 0) and STATE = Running (bit 16)
    /// (nRF52840 PS v1.11 CLOCK, register HFCLKSTAT).
    pub fn is_running() bool {
        const xtal_running: u32 = 1 << 16 | 1 << 0;
        return CLOCK.HFCLKSTAT.raw & xtal_running == xtal_running;
    }

    /// On nRF52, also wait until HFCLKSTAT no longer shows the crystal
    /// running, as nrfx's clock_stop does, so that a start right after the
    /// stop does not see the stopping crystal as running and skip its start.
    pub fn stop() void {
        if (microzig.options.hal.ble)
            @compileError("hal.clocks.hfxo.stop is unavailable with hal.ble");
        switch (version) {
            .nrf51 => {
                CLOCK.TASKS_HFCLKSTOP = 1;
            },
            .nrf52 => {
                CLOCK.TASKS_HFCLKSTOP.write_raw(1);
                while (is_running()) {}
            },
        }
    }
};

pub const lfclk = struct {
    const Source = union(enum(u2)) {
        RC = 0,
        Xtal: struct {
            external: bool,
            bypass: bool,
        } = 1,
        Synth = 2,
        fn validate(self: @This()) !void {
            // Valid settings:
            // SRC RC, External disabled, Bypass disabled
            // SRC Xtal, External disabled, Bypass disabled
            // SRC Xtal, External enabled, Bypass disabled
            // SRC Xtal, External enabled, Bypass enabled
            // SRC Synth, External disabled, Bypass disabled
            return switch (self) {
                .RC, .Synth => return,
                .Xtal => |v| if (v.bypass and !v.external) error.InvalidSource,
            };
        }
    };

    /// Calibrate the running LFRC. On nRF52 calibration needs the HFXO: "The
    /// HFCLK crystal oscillator has to be started (by triggering the
    /// HFCLKSTART task) in order for the calibration mechanism to work"
    /// (nRF52840 PS v1.11 CLOCK, Calibrating the 32.768 kHz RC oscillator).
    /// Start it for the calibration and stop it again if it was not running.
    /// The stop does not track other HFXO requesters, so call this before
    /// them, as hal.time.init does.
    pub fn calibrate() void {
        if (microzig.options.hal.ble)
            @compileError("hal.clocks.lfclk.calibrate is unavailable with hal.ble");
        switch (version) {
            .nrf51 => {
                CLOCK.EVENTS_DONE = 0;
                CLOCK.TASKS_CAL = 1;
                while (CLOCK.EVENTS_DONE == 0) {}
            },
            .nrf52 => {
                const started_hfxo = !hfxo.is_running();
                if (started_hfxo) hfxo.start();
                CLOCK.EVENTS_DONE.write_raw(0);
                CLOCK.TASKS_CAL.write_raw(1);
                while (CLOCK.EVENTS_DONE.raw == 0) {}
                if (started_hfxo) hfxo.stop();
            },
        }
    }

    pub fn set_source(comptime source: Source) void {
        if (microzig.options.hal.ble)
            @compileError("hal.clocks.lfclk.set_source is unavailable with hal.ble");
        switch (version) {
            .nrf51 => {
                CLOCK.LFCLKSRC.write(.{
                    .SRC = @fromBackingInt(@backingInt(source)),
                });
            },
            .nrf52 => {
                comptime source.validate() catch {
                    @compileError("Invalid clock source");
                };
                switch (source) {
                    .RC => CLOCK.LFCLKSRC.write(
                        .{ .SRC = .RC, .BYPASS = .Disabled, .EXTERNAL = .Disabled },
                    ),
                    .Xtal => |x| {
                        CLOCK.LFCLKSRC.write(.{
                            .SRC = .Xtal,
                            .BYPASS = @fromBackingInt(@intFromBool(x.bypass)),
                            .EXTERNAL = @fromBackingInt(@intFromBool(x.external)),
                        });
                    },
                    .Synth => CLOCK.LFCLKSRC.write(
                        .{ .SRC = .Synth, .BYPASS = .Disabled, .EXTERNAL = .Disabled },
                    ),
                }
            },
        }
    }

    pub fn get_source() Source {
        if (microzig.options.hal.ble)
            @compileError("hal.clocks.lfclk.get_source is unavailable with hal.ble");
        const source = CLOCK.LFCLKSRC.read();
        switch (version) {
            .nrf51 => {
                return switch (source.SRC) {
                    .RC => .RC,
                    .Xtal => .{ .Xtal = .{ .bypass = false, .external = false } },
                    .Synth => .Synth,
                    else => unreachable,
                };
            },
            .nrf52 => {
                return switch (source.SRC) {
                    .RC => .RC,
                    .Xtal => .{ .Xtal = .{
                        .bypass = if (source.BYPASS == .Enabled) true else false,
                        .external = if (source.EXTERNAL == .Enabled) true else false,
                    } },
                    .Synth => .Synth,
                    else => unreachable,
                };
            },
        }
    }

    /// Start the LFCLK and wait for this start. Clear LFCLKSTARTED first so
    /// that an event from an earlier start cannot end the wait.
    pub fn start() void {
        if (microzig.options.hal.ble)
            @compileError("hal.clocks.lfclk.start is unavailable with hal.ble");
        switch (version) {
            .nrf51 => {
                CLOCK.EVENTS_LFCLKSTARTED = 0;
                CLOCK.TASKS_LFCLKSTART = 1;
                while (CLOCK.EVENTS_LFCLKSTARTED == 0) {}
            },
            .nrf52 => {
                CLOCK.EVENTS_LFCLKSTARTED.write_raw(0);
                CLOCK.TASKS_LFCLKSTART.write_raw(1);
                while (CLOCK.EVENTS_LFCLKSTARTED.raw == 0) {}
            },
        }
    }

    pub fn stop() void {
        if (microzig.options.hal.ble)
            @compileError("hal.clocks.lfclk.stop is unavailable with hal.ble");
        switch (version) {
            .nrf51 => {
                CLOCK.TASKS_LFCLKSTOP = 1;
            },
            .nrf52 => {
                CLOCK.TASKS_LFCLKSTOP.write_raw(1);
            },
        }
    }
};
