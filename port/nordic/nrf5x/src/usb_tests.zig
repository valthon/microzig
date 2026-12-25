test "init masks and clears a bootloader's USBD interrupt before late OUT listen" {
    try @import("hal/usbd.zig").testing.init_interrupt();
}

test "late OUT listen pends the previously enabled USBD interrupt" {
    try @import("hal/usbd.zig").testing.late_listen();
}

test "failed wake prevents OUT and IN DMA without quarantine" {
    try @import("hal/usbd.zig").testing.wake_timeout();
}

test "host activity exits low power before reset or setup processing" {
    try @import("hal/usbd.zig").testing.host_activity();
}

test "ISR poll leaves control OUT DMA for foreground" {
    try @import("hal/usbd.zig").testing.foreground_poll();
}

test "CDC reads notified OUT across suspend without a successful wake" {
    try @import("hal/usbd.zig").testing.cdc_out_suspend();
}

test "CDC IN survives wake timeout and completes after host resume" {
    try @import("hal/usbd.zig").testing.cdc_in_wake_timeout();
}

test "Nordic VBUS detach starts the next CDC session afresh" {
    try usbd.testing.session_across_detach();
}

test "Nordic DTR follows accepted CDC line-state requests" {
    try usbd.testing.accepted_line_state();
}

test "Nordic DTR counts independent CDC interfaces and clears them on reconfiguration" {
    try usbd.testing.dtr_across_interfaces();
}

test "reselecting the active USB configuration invalidates the previous CDC lifetime" {
    try @import("hal/usbd.zig").testing.configuration_reselection();
}

test "clearing a Nordic OUT halt resets DATA0 and releases only an empty stalled slot" {
    try @import("hal/usbd.zig").testing.halt_out_clear();
}

test "clearing a Nordic IN halt resets DATA0 before clearing EPSTALL" {
    try @import("hal/usbd.zig").testing.halt_in_clear();
}

test "Nordic halt wakes the peripheral before writing EPSTALL" {
    try @import("hal/usbd.zig").testing.halt_wake();
}

test "Nordic halt wake timeout leaves the Halt bit clear and does not write EPSTALL" {
    try @import("hal/usbd.zig").testing.halt_wake_timeout();
}

test "Nordic reset, close and detach retire endpoint halts" {
    try @import("hal/usbd.zig").testing.halt_retirement();
}

const std = @import("std");
const microzig = @import("microzig");
const usbd = @import("hal/usbd.zig");
const USBD = usbd.USBD;
const quiet_expected_warnings = usbd.testing.quiet_expected_warnings;
const bus_io = @import("hal/usbd/suspend_test_io.zig");
const usb = microzig.core.usb;
const regs = microzig.chip.peripherals.USBD;
const cause_suspend = 1 << 8;
const cause_resume = 1 << 9;
const ready = 1 << 11;

const CountingController = struct {
    events: [12]u8 = undefined,
    len: usize = 0,
    write_on_buffer: ?usb.types.Endpoint.Num = null,
    /// Latch a bus reset and a SUSPEND while the SETUP is being dispatched.
    reset_on_setup: bool = false,
    /// Record the port's bus state and try a remote wakeup inside `on_bus_reset`.
    probe_reset: ?*USBD = null,
    state_at_reset: ?@FieldType(USBD, "bus_state") = null,
    wakeup_at_reset: ?usb.RemoteWakeupError!void = null,

    fn record(self: *CountingController, event: u8) void {
        self.events[self.len] = event;
        self.len += 1;
    }

    fn expect(self: *const CountingController, expected: []const u8) !void {
        try std.testing.expectEqualStrings(expected, self.events[0..self.len]);
    }

    pub fn on_suspend(self: *CountingController, _: *usb.DeviceInterface) void {
        self.record('s');
    }

    pub fn on_resume(self: *CountingController, _: *usb.DeviceInterface) void {
        self.record('r');
    }

    pub fn on_bus_reset(self: *CountingController, itf: *usb.DeviceInterface) void {
        self.record('b');
        if (self.probe_reset) |dev| {
            self.state_at_reset = dev.bus_state;
            self.wakeup_at_reset = itf.signal_resume();
        }
    }

    pub fn on_setup_req(self: *CountingController, _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {
        self.record('p');
        if (self.reset_on_setup) {
            regs.EVENTS_USBRESET.raw = 1;
            bus_io.latch_cause(cause_suspend);
        }
    }

    pub fn on_buffer(self: *CountingController, itf: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {
        self.record('c');
        if (self.write_on_buffer) |ep| _ = itf.ep_writev(ep, &.{"x"});
    }
};

fn connected() USBD {
    bus_io.reset();
    var dev: USBD = .init();
    // `init` enables the counter for the EP0 confirm waits; these tests check that
    // `signal_resume` enables it itself.
    bus_io.counter_enabled = false;
    dev.power = .connected;
    return dev;
}

fn publish_suspend(dev: *USBD, ctl: *CountingController) !void {
    regs.EVENTCAUSE.raw = cause_suspend;
    dev.poll(ctl);
    try std.testing.expectEqual(.suspended, dev.bus_state);
    try std.testing.expect(dev.low_power);
    microzig.testing_io.wake_ready = true;
}

fn sof_during_wait() void {
    if (bus_io.cycle >= 128_000) bus_io.latch_sof();
}

fn sof_after_drive() void {
    if (bus_io.drive_at != null) bus_io.latch_sof();
}

fn suspend_after_drive() void {
    if (bus_io.drive_at != null) {
        // A preempted 6 ms wait returns after the 5 ms drive and 3 ms idle.
        bus_io.cycle +%= 576_000;
        bus_io.latch_cause(cause_suspend);
        bus_io.on_cycle = null;
    }
}

test "Nordic remote wakeup waits T_WTRSM and reports resume only on host activity" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    // A latched SUSPEND before DPDMDRIVE belongs to the previous idle.
    regs.EVENTCAUSE.raw = cause_suspend;
    try dev.interface.signal_resume();
    try std.testing.expect(bus_io.counter_enabled);
    try std.testing.expect(bus_io.drive_at.? >= 352_000);
    try std.testing.expect(bus_io.cycle -% bus_io.drive_at.? >= 384_000);
    try std.testing.expectEqual(0, bus_io.cause_at_drive & cause_suspend);
    try std.testing.expectEqual(0, regs.EVENTCAUSE.raw & cause_resume);
    try std.testing.expect(bus_io.sof_interrupt);
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expectEqual(.waking, dev.bus_state);
    try std.testing.expect(!dev.low_power);

    // A long host K produces no SOF and is not idle evidence.
    bus_io.cycle +%= 6_400_000;
    regs.EVENTCAUSE.raw = cause_resume | cause_suspend;
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expectEqual(.waking, dev.bus_state);
    try std.testing.expect(!dev.low_power);

    bus_io.latch_sof();
    regs.EVENTCAUSE.raw = cause_suspend;
    dev.poll(&ctl);
    try ctl.expect("sr");
    try std.testing.expectEqual(.awake, dev.bus_state);
    try std.testing.expect(!dev.low_power);
    try std.testing.expect(!bus_io.sof_interrupt);
}

test "Nordic waking preserves SOF and SUSPEND latched during the post-drive wait" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |host_wakes| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        bus_io.on_cycle = if (host_wakes) sof_after_drive else suspend_after_drive;
        try dev.interface.signal_resume();
        try std.testing.expectEqual(host_wakes, bus_io.sof);
        try std.testing.expectEqual(!host_wakes, regs.EVENTCAUSE.raw & cause_suspend != 0);
        dev.poll(&ctl);
        try std.testing.expectEqual(@as(@TypeOf(dev.bus_state), if (host_wakes) .awake else .suspended), dev.bus_state);
        try std.testing.expect(!bus_io.sof_interrupt);
        if (host_wakes) {
            try ctl.expect("sr");
        } else {
            try ctl.expect("s");
            try std.testing.expect(dev.low_power);
            const previous_drive = bus_io.drive_at.?;
            try dev.interface.signal_resume();
            try std.testing.expect(bus_io.drive_at.? > previous_drive);
            try ctl.expect("s");
        }
    }
}

test "Nordic wakeup refuses when live SOFs relatch during the guard" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    bus_io.latch_sof();
    try std.testing.expect(!microzig.testing_io.irq_pending);
    bus_io.on_cycle = sof_during_wait;
    try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
    try std.testing.expect(bus_io.sof);
    try std.testing.expect(bus_io.sof_interrupt);
    try std.testing.expect(microzig.testing_io.irq_pending);
    try std.testing.expectEqual(null, bus_io.drive_at);
    regs.EVENTCAUSE.raw = cause_suspend;
    dev.poll(&ctl);
    try ctl.expect("sr");
    try std.testing.expect(!dev.low_power);
    try std.testing.expect(!bus_io.sof);
    try std.testing.expect(!bus_io.sof_interrupt);
}

test "Nordic wakeup drops a stale SOF in normal mode and in low power" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |low_power| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        dev.low_power = low_power;
        bus_io.latch_sof();
        regs.EVENTCAUSE.raw = cause_suspend;
        if (low_power) {
            dev.poll(&ctl);
            try ctl.expect("s");
            try std.testing.expect(bus_io.sof);
        }
        try dev.interface.signal_resume();
        try std.testing.expect(bus_io.drive_at.? >= 352_000);
        try std.testing.expect(!bus_io.sof);
        try std.testing.expect(!bus_io.sof_pended_on_enable);
        try std.testing.expectEqual(0, bus_io.cause_at_drive & cause_suspend);
        dev.poll(&ctl);
        try ctl.expect("s");
        try std.testing.expectEqual(.waking, dev.bus_state);
    }
}

test "Nordic wake timeout keeps the SOF interrupt disabled in low power" {
    defer bus_io.reset();
    const log_level = quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    microzig.testing_io.wake_ready = false;
    bus_io.latch_sof();
    try std.testing.expectError(error.Timeout, dev.interface.signal_resume());
    try std.testing.expect(dev.low_power);
    try std.testing.expect(!bus_io.sof_interrupt);
    try std.testing.expect(bus_io.sof);
    try std.testing.expectEqual(null, bus_io.drive_at);
    dev.poll(&ctl);
    try ctl.expect("s");
}

fn stop_counter_after_drive() void {
    if (bus_io.drive_at != null) bus_io.counter_running = false;
}

test "Nordic counter preflight failure preserves USB state" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |counter_available| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        bus_io.counter_available = counter_available;
        bus_io.counter_running = false;
        bus_io.latch_sof();
        regs.EVENTCAUSE.raw = cause_suspend;
        regs.EVENTS_USBEVENT.raw = 1;
        const sof_clears = bus_io.sof_clears;

        try std.testing.expectError(error.Timeout, dev.interface.signal_resume());
        try std.testing.expectEqual(.suspended, dev.bus_state);
        try std.testing.expect(dev.low_power);
        try std.testing.expectEqual(1, regs.LOWPOWER.raw);
        try std.testing.expect(!bus_io.sof_interrupt);
        try std.testing.expect(bus_io.sof);
        try std.testing.expectEqual(sof_clears, bus_io.sof_clears);
        try std.testing.expectEqual(cause_suspend, regs.EVENTCAUSE.raw);
        try std.testing.expectEqual(1, regs.EVENTS_USBEVENT.raw);
        try std.testing.expect(!microzig.testing_io.irq_pending);
        try std.testing.expectEqual(null, bus_io.drive_at);
        try ctl.expect("s");
    }
}

fn stop_counter_during_idle_guard() void {
    if (!bus_io.sof_interrupt) return;
    bus_io.counter_running = false;
    bus_io.latch_cause(cause_suspend);
    bus_io.latch_sof();
    microzig.testing_io.irq_enabled = true;
    bus_io.take_irq(); // The handler consumes the pend and masks the IRQ.
    bus_io.on_cycle = null;
}

test "Nordic counter stall during the idle guard preserves SOF and repends USBD" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    bus_io.on_cycle = stop_counter_during_idle_guard;

    try std.testing.expectError(error.Timeout, dev.interface.signal_resume());
    try std.testing.expectEqual(null, bus_io.drive_at);
    try std.testing.expectEqual(.suspended, dev.bus_state);
    try std.testing.expect(!dev.low_power);
    try std.testing.expectEqual(0, regs.LOWPOWER.raw);
    try std.testing.expect(bus_io.sof_interrupt);
    try std.testing.expect(bus_io.sof);
    try std.testing.expectEqual(cause_suspend, regs.EVENTCAUSE.raw);
    try std.testing.expectEqual(0, regs.EVENTS_USBEVENT.raw);
    try std.testing.expect(!microzig.testing_io.irq_enabled);
    try std.testing.expect(microzig.testing_io.irq_pending);
    try ctl.expect("s");
}

test "Nordic counter stall after the drive preserves waking" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    bus_io.on_cycle = stop_counter_after_drive;
    try std.testing.expectError(error.Timeout, dev.interface.signal_resume());
    try std.testing.expect(bus_io.drive_at != null);
    try std.testing.expectEqual(.waking, dev.bus_state);
    try std.testing.expectEqual(0, regs.EVENTCAUSE.raw & cause_resume);
    try std.testing.expectEqual(0, regs.EVENTS_USBEVENT.raw);
    bus_io.latch_cause(cause_suspend);
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expectEqual(.suspended, dev.bus_state);
}

test "Nordic wakeup refuses from awake and waking" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |waking| {
        var dev = connected();
        if (waking) {
            var ctl: CountingController = .{};
            try publish_suspend(&dev, &ctl);
            try dev.interface.signal_resume();
        }
        const before = dev.bus_state;
        const drive_at = bus_io.drive_at;
        const power_reads = bus_io.power_reads;
        try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
        try std.testing.expectEqual(before, dev.bus_state);
        try std.testing.expectEqual(drive_at, bus_io.drive_at);
        try std.testing.expectEqual(power_reads, bus_io.power_reads);
    }
}

test "Nordic wakeup preserves pending host events on both readiness paths" {
    defer bus_io.reset();
    const log_level = quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    for ([_]bool{ false, true }) |wake_ready| {
        for ([_]enum { resume_event, setup, reset }{ .resume_event, .setup, .reset }) |event| {
            var dev = connected();
            var ctl: CountingController = .{};
            try publish_suspend(&dev, &ctl);
            microzig.testing_io.wake_ready = wake_ready;
            switch (event) {
                .resume_event => bus_io.latch_cause(cause_resume),
                .setup => regs.EVENTS_EP0SETUP.raw = 1,
                .reset => regs.EVENTS_USBRESET.raw = 1,
            }
            microzig.testing_io.irq_pending = false;

            try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
            try std.testing.expectEqual(null, bus_io.drive_at);
            try std.testing.expectEqual(.suspended, dev.bus_state);
            try std.testing.expectEqual(!wake_ready, dev.low_power);
            try std.testing.expectEqual(wake_ready, bus_io.sof_interrupt);
            try std.testing.expectEqual(0, regs.EVENTS_USBEVENT.raw);
            switch (event) {
                .resume_event => {
                    try std.testing.expectEqual(cause_resume, regs.EVENTCAUSE.raw);
                    try std.testing.expect(microzig.testing_io.irq_pending);
                },
                .setup => try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw),
                .reset => try std.testing.expectEqual(1, regs.EVENTS_USBRESET.raw),
            }
        }
    }
}

test "Nordic bus reset reports resume from suspend and from a wakeup in progress" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |waking| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        if (waking) try dev.interface.signal_resume();
        regs.EVENTS_USBRESET.raw = 1;
        regs.EVENTCAUSE.raw = cause_suspend | cause_resume | ready;
        dev.poll(&ctl);
        try ctl.expect("srb");
        try std.testing.expectEqual(.awake, dev.bus_state);
        try std.testing.expectEqual(ready, regs.EVENTCAUSE.raw);
        try std.testing.expect(!bus_io.sof_interrupt);
    }
}

test "Nordic SETUP reconciles before dispatch and suppresses an older SUSPEND" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |waking| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        if (waking) try dev.interface.signal_resume() else dev.low_power = false;
        regs.EVENTS_EP0SETUP.raw = 1;
        regs.EVENTCAUSE.raw = cause_suspend;
        dev.poll(&ctl);
        try ctl.expect("srp");
        try std.testing.expect(!dev.low_power);
        try std.testing.expectEqual(.awake, dev.bus_state);
    }
}

fn latch_suspend_at_tail() void {
    bus_io.latch_cause(cause_suspend);
}

test "Nordic wakeup notification preserves causes on both sides of the tail read" {
    defer bus_io.reset();
    for ([_]enum { empty, pending, arrives_after_sample, irq_enabled, refused }{
        .empty, .pending, .arrives_after_sample, .irq_enabled, .refused,
    }) |scenario| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        switch (scenario) {
            .pending => bus_io.on_cycle = suspend_after_drive,
            .arrives_after_sample => bus_io.on_tail_read = latch_suspend_at_tail,
            .irq_enabled => microzig.testing_io.irq_enabled = true,
            .refused => bus_io.latch_cause(cause_resume),
            .empty => {},
        }
        if (scenario == .refused) {
            microzig.testing_io.irq_pending = false;
            try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
            try std.testing.expect(microzig.testing_io.irq_pending);
            try std.testing.expectEqual(cause_resume, regs.EVENTCAUSE.raw & cause_resume);
        } else {
            try dev.interface.signal_resume();
        }

        try std.testing.expectEqual(scenario == .arrives_after_sample, regs.EVENTS_USBEVENT.raw != 0);
        if (scenario == .irq_enabled) try std.testing.expect(!microzig.testing_io.irq_enabled);
        bus_io.take_irq();
        dev.poll(&ctl);
        try std.testing.expectEqual(0, regs.EVENTS_USBEVENT.raw);
        bus_io.take_irq();
        try std.testing.expectEqual(1, bus_io.irq_entries);
    }
}

test "Nordic quarantine only resumes on host evidence and clears the SOF interrupt" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |detach| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        try dev.interface.signal_resume();
        dev.dma.faulted = true;
        const sof_clears = bus_io.sof_clears;
        regs.EVENTCAUSE.raw = cause_resume | cause_suspend;
        dev.poll(&ctl);
        try ctl.expect("s");
        try std.testing.expectEqual(.waking, dev.bus_state);
        if (detach) bus_io.power.VBUSDETECT = .NoVbus else bus_io.latch_sof();
        dev.poll(&ctl);
        dev.poll(&ctl);
        try ctl.expect(if (detach) "sb" else "sr");
        try std.testing.expectEqual(.awake, dev.bus_state);
        try std.testing.expectEqual(cause_resume | cause_suspend, regs.EVENTCAUSE.raw);
        try std.testing.expectEqual(sof_clears, bus_io.sof_clears);
        try std.testing.expect(!bus_io.sof_interrupt);
        try std.testing.expect(!dev.is_connected());
    }
}

test "Nordic VBUS detach wins over pending events in healthy and quarantined polls" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |faulted| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        dev.dma.faulted = faulted;
        microzig.testing_io.wake_ready = false;
        regs.EVENTCAUSE.raw = cause_resume | cause_suspend;
        regs.EVENTS_USBRESET.raw = 1;
        regs.EVENTS_EP0SETUP.raw = 1;
        regs.USBPULLUP.raw = 1;
        regs.ENABLE.raw = 1;
        bus_io.power.VBUSDETECT = .NoVbus;
        dev.poll(&ctl);
        try ctl.expect("sb");
        try std.testing.expectEqual(.awake, dev.bus_state);
        try std.testing.expect(!dev.is_connected());
        try std.testing.expectEqual(1, regs.EVENTS_USBRESET.raw);
        try std.testing.expectEqual(1, regs.EVENTS_EP0SETUP.raw);
        try std.testing.expectEqual(cause_resume | cause_suspend, regs.EVENTCAUSE.raw);
        try std.testing.expectEqual(@intFromBool(faulted), regs.ENABLE.raw);
    }
}

test "Nordic poll samples VBUS once" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    bus_io.unplug_after_read = true;
    const before = bus_io.power_reads;
    dev.poll(&ctl);
    try std.testing.expectEqual(before + 1, bus_io.power_reads);
    try std.testing.expect(dev.is_connected());
    dev.poll(&ctl);
    try std.testing.expect(!dev.is_connected());
    try ctl.expect("sb");
}

test "Nordic wakeup refuses absent VBUS at entry and after attempting to wake" {
    defer bus_io.reset();
    const log_level = quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    for ([_]enum { absent_at_entry, lost_in_guard, lost_on_wake_timeout }{
        .absent_at_entry, .lost_in_guard, .lost_on_wake_timeout,
    }) |scenario| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        microzig.testing_io.wake_ready = scenario != .lost_on_wake_timeout;
        if (scenario == .absent_at_entry) {
            bus_io.power.VBUSDETECT = .NoVbus;
        } else {
            bus_io.unplug_after_read = true;
        }
        const before = bus_io.power_reads;
        regs.EVENTS_USBEVENT.raw = 1;

        try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
        try std.testing.expectEqual(null, bus_io.drive_at);
        try std.testing.expectEqual(.suspended, dev.bus_state);
        try std.testing.expectEqual(scenario != .lost_in_guard, dev.low_power);
        try std.testing.expectEqual(scenario == .lost_in_guard, bus_io.sof_interrupt);
        try std.testing.expectEqual(scenario != .absent_at_entry, bus_io.counter_enabled);
        try std.testing.expectEqual(@as(usize, if (scenario == .absent_at_entry) 1 else 2), bus_io.power_reads - before);
        try std.testing.expectEqual(@intFromBool(scenario == .absent_at_entry), regs.EVENTS_USBEVENT.raw);
    }
}

test "Nordic attach drops a SUSPEND left by the previous attachment" {
    defer bus_io.reset();
    const log_level = quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    bus_io.power.VBUSDETECT = .NoVbus;
    regs.EVENTCAUSE.raw = cause_suspend;
    dev.poll(&ctl);
    try ctl.expect("sb");
    bus_io.power.VBUSDETECT = .VbusPresent;
    dev.poll(&ctl); // Observe disable completion and start the detach hold.
    microzig.testing_io.rtc_ticks +%= usbd.testing.detach_hold_ticks;
    dev.poll(&ctl);
    try std.testing.expectEqual(.enabling, dev.power);
    regs.EVENTCAUSE.raw |= ready;
    dev.poll(&ctl);
    dev.poll(&ctl);
    try std.testing.expect(dev.is_connected());
    try ctl.expect("sb");
    try std.testing.expectEqual(0, regs.EVENTCAUSE.raw & cause_suspend);
}

test "Nordic VBUS loss while suspended publishes awake before retiring the runtime" {
    defer bus_io.reset();
    // Suspended in low power, and waking with the SOF interrupt armed.
    for ([_]bool{ false, true }) |waking| {
        var dev = connected();
        var ctl: CountingController = .{ .probe_reset = &dev };
        try publish_suspend(&dev, &ctl);
        if (waking) {
            try dev.interface.signal_resume();
            try std.testing.expectEqual(.waking, dev.bus_state);
            try std.testing.expect(bus_io.sof_interrupt);
        } else {
            try std.testing.expectEqual(1, regs.LOWPOWER.raw);
        }
        const drive_at = bus_io.drive_at;
        // VBUS is already back: only the removal latch reports the detach.
        microzig.chip.peripherals.POWER.EVENTS_USBREMOVED.raw = 1;
        dev.poll(&ctl);
        try ctl.expect("sb");
        try std.testing.expectEqual(.awake, ctl.state_at_reset.?);
        try std.testing.expectError(error.NotSuspended, ctl.wakeup_at_reset.?);
        try std.testing.expectEqual(drive_at, bus_io.drive_at);
        try std.testing.expectEqual(.awake, dev.bus_state);
        try std.testing.expect(!bus_io.sof_interrupt);
        try std.testing.expectEqual(0, regs.LOWPOWER.raw);
        try std.testing.expect(!dev.is_connected());
    }
}

fn relatch_setup_at_snapshot(access: usbd.testing.RegisterAccess) void {
    if (access == .setup_snapshot) regs.EVENTS_EP0SETUP.raw = 1;
}

fn latch_reset_at_snapshot(access: usbd.testing.RegisterAccess) void {
    if (access == .setup_snapshot) regs.EVENTS_USBRESET.raw = 1;
}

test "Nordic superseded SETUP still reports the resume before the newer request" {
    defer bus_io.reset();
    for ([_]*const fn (usbd.testing.RegisterAccess) void{
        relatch_setup_at_snapshot, latch_reset_at_snapshot,
    }) |supersede| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        // A failed wake left the peripheral in normal mode with the bus suspended.
        dev.low_power = false;
        regs.EVENTCAUSE.raw = cause_suspend;
        regs.EVENTS_EP0SETUP.raw = 1;
        {
            usbd.testing.on_register_access = supersede;
            defer usbd.testing.on_register_access = null;
            dev.poll(&ctl);
        }
        try ctl.expect("sr");
        try std.testing.expectEqual(.awake, dev.bus_state);
        try std.testing.expect(!dev.low_power);
        dev.poll(&ctl);
        try ctl.expect(if (supersede == &relatch_setup_at_snapshot) "srp" else "srb");
    }
}

test "Nordic unread suspend during low power does not put a resumed bus back to sleep" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    regs.EVENTCAUSE.raw = cause_suspend;
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expect(dev.low_power);
    regs.EVENTCAUSE.raw |= cause_resume;
    dev.poll(&ctl);
    try ctl.expect("sr");
    try std.testing.expect(!dev.low_power);
}

fn latch_resume_in_dma() void {
    bus_io.latch_cause(cause_resume);
}

fn latch_setup_in_dma() void {
    regs.EVENTS_EP0SETUP.raw = 1;
}

fn latch_reset_in_dma() void {
    regs.EVENTS_USBRESET.raw = 1;
}

fn complete_first_dma() void {
    microzig.testing_io.dma_ready = false;
    bus_io.on_dma_start = latch_resume_in_dma;
}

/// EP0 DMA starts through the SETUP-supersession check, not `start_dma`; run the
/// same hook right after its task write.
fn dma_hook_at_ep0_task(access: usbd.testing.RegisterAccess) void {
    if (access != .ep0_task_write) return;
    if (bus_io.on_dma_start) |hook| hook();
}

test "Nordic DMA fault exits reconcile pending host evidence in every packet path" {
    defer bus_io.reset();
    const log_level = quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    usbd.testing.on_register_access = dma_hook_at_ep0_task;
    defer usbd.testing.on_register_access = null;
    const Scenario = enum { pending_in, ep0_in, ep0_out, data_in, data_out, data_out_callback, ep0_out_callback };
    for ([_]Scenario{
        .pending_in, .ep0_in, .ep0_out, .data_in, .data_out, .data_out_callback, .ep0_out_callback,
    }) |scenario| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        dev.low_power = false;
        regs.EPINEN.raw = 3;
        bus_io.on_dma_start = latch_resume_in_dma;
        switch (scenario) {
            .pending_in => dev.in_pending[1] = 1,
            .ep0_in => {
                regs.EVENTS_EP0DATADONE.raw = 1;
                dev.control.direction = .in;
                dev.control.remaining = 1;
                dev.ep0_owned = true;
                ctl.write_on_buffer = .ep0;
            },
            .ep0_out, .ep0_out_callback => {
                regs.EVENTS_EP0DATADONE.raw = 1;
                dev.control.remaining = 1;
                dev.control.deliver = true;
                dev.ep0_owned = true;
                if (scenario == .ep0_out_callback) {
                    // The low-power gate sees RESUME before the OUT callback
                    // submits the DMA that faults.
                    dev.low_power = true;
                    regs.EVENTCAUSE.raw = cause_resume;
                    microzig.testing_io.dma_ready = true;
                    bus_io.on_dma_start = complete_first_dma;
                    ctl.write_on_buffer = @fromBackingInt(1);
                }
            },
            .data_in => {
                regs.EVENTS_EPDATA.raw = 1;
                regs.EPDATASTATUS.raw = 1 << 1;
                dev.in_busy[1] = true;
                ctl.write_on_buffer = @fromBackingInt(1);
            },
            .data_out, .data_out_callback => {
                dev.out.arrived(1);
                _ = dev.out.listen(1);
                if (scenario == .data_out_callback) {
                    microzig.testing_io.dma_ready = true;
                    bus_io.on_dma_start = complete_first_dma;
                    ctl.write_on_buffer = @fromBackingInt(1);
                }
            },
        }
        dev.poll(&ctl);
        try std.testing.expect(dev.dma.faulted);
        const called_buffer = switch (scenario) {
            .ep0_in, .data_in, .data_out_callback, .ep0_out_callback => true,
            else => false,
        };
        const expected = if (scenario == .ep0_out_callback) "src" else if (called_buffer) "scr" else "sr";
        try ctl.expect(expected);
        dev.poll(&ctl);
        try ctl.expect(expected);
        try std.testing.expectEqual(cause_resume, regs.EVENTCAUSE.raw);
    }
}

test "Nordic quarantine finds late SETUP and reset as well as a foreground write's RESUME" {
    defer bus_io.reset();
    const log_level = quiet_expected_warnings();
    defer std.testing.log_level = log_level;
    for ([_]*const fn () void{ latch_setup_in_dma, latch_reset_in_dma, latch_resume_in_dma }) |latch| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        bus_io.on_dma_start = latch;
        if (latch == &latch_resume_in_dma) {
            regs.EPINEN.raw = 3;
            _ = dev.interface.ep_writev(@fromBackingInt(1), &.{"x"});
            try std.testing.expect(dev.dma.faulted);
            try ctl.expect("s");
        } else {
            dev.low_power = false;
            dev.in_pending[1] = 1;
        }
        dev.poll(&ctl);
        try std.testing.expect(dev.dma.faulted);
        try ctl.expect("sr");
        try std.testing.expectError(error.Timeout, dev.interface.signal_resume());
    }
}

test "Nordic reset latched during SETUP dispatch leaves an older SUSPEND to the reset branch" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{ .reset_on_setup = true };
    regs.EVENTS_EP0SETUP.raw = 1;
    dev.poll(&ctl);
    try ctl.expect("p");
    try std.testing.expectEqual(.awake, dev.bus_state);
    try std.testing.expect(!dev.low_power);
    try std.testing.expectEqual(0, regs.LOWPOWER.raw);
    ctl.reset_on_setup = false;
    dev.poll(&ctl);
    try ctl.expect("pb");
    try std.testing.expectEqual(.awake, dev.bus_state);
    try std.testing.expect(!dev.low_power);
    try std.testing.expectEqual(0, regs.EVENTCAUSE.raw & cause_suspend);
}

test "Nordic suspend and resume work without optional controller callbacks" {
    defer bus_io.reset();
    const Controller = struct {
        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
        pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
    };
    var dev = connected();
    var ctl: Controller = .{};
    regs.EVENTCAUSE.raw = cause_suspend;
    dev.poll(&ctl);
    try std.testing.expectEqual(.suspended, dev.bus_state);
    regs.EVENTCAUSE.raw = cause_resume;
    dev.poll(&ctl);
    try std.testing.expectEqual(.awake, dev.bus_state);
}

test "Nordic a counting controller sees suspend and resume alternate" {
    defer bus_io.reset();
    var dev = connected();
    var ctl: CountingController = .{};
    try publish_suspend(&dev, &ctl);
    bus_io.on_cycle = suspend_after_drive;
    try dev.interface.signal_resume();
    dev.poll(&ctl);
    try ctl.expect("s");
    microzig.testing_io.wake_ready = true;
    try dev.interface.signal_resume();
    regs.EVENTCAUSE.raw = cause_resume;
    dev.poll(&ctl);
    try ctl.expect("s");
    bus_io.latch_sof();
    dev.poll(&ctl);
    try ctl.expect("sr");
    try publish_suspend(&dev, &ctl);
    bus_io.power.VBUSDETECT = .NoVbus;
    dev.poll(&ctl);
    try ctl.expect("srsb");
}

test "Nordic pending resume precedes control and data completions" {
    defer bus_io.reset();
    for ([_]bool{ false, true }) |low_power| {
        var dev = connected();
        var ctl: CountingController = .{};
        try publish_suspend(&dev, &ctl);
        dev.low_power = low_power;
        regs.EVENTCAUSE.raw = cause_resume;
        regs.EVENTS_EP0DATADONE.raw = 1;
        dev.control.direction = .in;
        dev.control.remaining = 1;
        regs.EVENTS_EPDATA.raw = 1;
        regs.EPDATASTATUS.raw = 1 << 1;
        dev.in_busy[1] = true;
        dev.poll(&ctl);
        try ctl.expect("srcc");
    }
}
