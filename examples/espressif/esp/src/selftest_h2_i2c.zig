//! No-wiring exchange between the H2's two HP I2C controllers.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const selftest = @import("h2_bus_selftest.zig");
const PCNT = microzig.chip.peripherals.PCNT;
const PCR = microzig.chip.peripherals.PCR;
const PWM = microzig.chip.peripherals.MCPWM0;
const irq = microzig.cpu.interrupt;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .interrupt1 = .{ .c = recovery_clock_interrupt } },
};
comptime {
    microzig.export_startup();
}

const address = 0x42;
const target_address: hal.i2c.Address = @fromBackingInt(@as(u7, address));
const timeout: microzig.drivers.time.Duration = .from_ms(25);
const write_data = [_]u8{ 0x96, 0x38, 0xc5 };
const read_data = [_]u8{ 0x69, 0xc7, 0x3a, 0x08 };
const recovery_data = [_]u8{ 0x00, 0x00 };
// UM10204 Rev. 7.0 §3.1.16. Count complete pulses independently of
// the value programmed by the driver.
const recovery_clocks = 9;

const master_data = selftest.pads[0];
const bus_clock = selftest.pads[1];
const target_data = selftest.pads[2];
const combined_data = selftest.pads[3];
const mirror_clock = selftest.pads[4];

fn recovery_clock_interrupt(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    mirror_clock.clear_interrupt();
    // Each pulse starts low. After eight rising edges, the next fall
    // starts the ninth pulse. The mirror excludes the GPIO STOP clock.
    if (PCNT.U1_CNT.read().PULSE_CNT_U == recovery_clocks - 1) {
        target_data.put(1);
        irq.disable(.interrupt1);
    }
}

const Evidence = struct {
    phase: enum {
        combine_sda,
        master_init,
        transfer_write,
        transfer_scl,
        repeated_start,
        nack_probe,
        hold_control_before,
        hold_probe,
        hold_control_after,
        recovery_idle,
        recovery_address,
        recovery_arm,
        recovery_pulses,
        recovery_scl,
        recovery_stop,
        recovery_probe,
    } = .combine_sda,
    timing: ?selftest.Timing = null,
    comparison: ?struct { name: []const u8, measured: u32, expected: u32 } = null,
    snapshot: ?Snapshot = null,
    counts_active: bool = false,
    capture_pulses: ?usize = null,
    capture_low_pulses: ?usize = null,

    const Snapshot = struct {
        gpio: [5]u1,
        master_sr: u32,
        master_int_raw: u32,
        master_ctr: u32,
        master_scl_sp_conf: u32,
        target_sr: u32,
        target_int_raw: u32,
        target_ctr: u32,
        stops: ?u16,
        clocks: ?u16,
        held_clocks: ?u16,
        target_releases: ?u16,
    };

    fn expect(self: *Evidence, name: []const u8, measured: u32, expected: u32, err: anyerror) !void {
        if (measured == expected) return;
        self.comparison = .{ .name = name, .measured = measured, .expected = expected };
        return err;
    }

    fn record(self: *Evidence, master: hal.i2c.I2C, target: hal.i2c.I2C) void {
        if (self.snapshot != null) return;
        const recovery_counts_active = self.counts_active and switch (self.phase) {
            .recovery_pulses, .recovery_scl, .recovery_stop, .recovery_probe => true,
            else => false,
        };
        self.snapshot = .{
            .gpio = .{ bus_clock.read(), master_data.read(), target_data.read(), combined_data.read(), mirror_clock.read() },
            .master_sr = master.regs.SR.raw,
            .master_int_raw = master.regs.INT_RAW.raw,
            .master_ctr = master.regs.CTR.raw,
            .master_scl_sp_conf = master.regs.SCL_SP_CONF.raw,
            .target_sr = target.regs.SR.raw,
            .target_int_raw = target.regs.INT_RAW.raw,
            .target_ctr = target.regs.CTR.raw,
            .stops = if (self.counts_active) stop_count() else null,
            .clocks = if (recovery_counts_active) PCNT.U1_CNT.read().PULSE_CNT_U else null,
            .held_clocks = if (recovery_counts_active) PCNT.U2_CNT.read().PULSE_CNT_U else null,
            .target_releases = if (recovery_counts_active) PCNT.U3_CNT.read().PULSE_CNT_U else null,
        };
    }
};

fn mask(index: u1) hal.system.PeripheralMask {
    return if (index == 0) .{ .i2c_ext0 = true } else .{ .i2c_ext1 = true };
}

fn prepare_target(index: u1, target: hal.i2c.I2C, payload: []const u8) void {
    // ESP-IDF v6.1.1 soc/esp32h2/include/soc/soc_caps.h documents two HP
    // controllers and slave support. i2c_ll.h and H2 TRM v1.2 §30.4.14
    // describe the slave configuration and FIFO preloaded auto-start.
    hal.system.enable_clocks_and_release_reset(mask(index));
    hal.system.peripheral_reset(mask(index));
    if (index == 0) {
        PCR.I2C0_SCLK_CONF.modify(.{ .I2C0_SCLK_SEL = 0, .I2C0_SCLK_DIV_NUM = 0, .I2C0_SCLK_EN = 1 });
    } else {
        PCR.I2C1_SCLK_CONF.modify(.{ .I2C1_SCLK_SEL = 0, .I2C1_SCLK_DIV_NUM = 0, .I2C1_SCLK_EN = 1 });
    }
    const regs = target.regs;
    regs.CTR.write(.{ .MS_MODE = 0, .ARBITRATION_EN = 0, .SDA_FORCE_OUT = 1, .SLV_TX_AUTO_START_EN = 1 });
    regs.INT_ENA.write_raw(0);
    regs.SLAVE_ADDR.write(.{ .SLAVE_ADDR = address, .ADDR_10BIT_EN = 0 });
    regs.FIFO_CONF.modify(.{ .NONFIFO_EN = 0, .FIFO_PRT_EN = 1 });
    regs.TO.write(.{ .TIME_OUT_EN = 0 });
    regs.SCL_STRETCH_CONF.modify(.{ .SLAVE_SCL_STRETCH_EN = 0 });
    regs.SDA_HOLD.write(.{ .TIME = 10 });
    regs.SDA_SAMPLE.write(.{ .TIME = 10 });
    regs.CTR.modify(.{ .CONF_UPGATE = 1 });
    for (payload) |byte| regs.DATA.write(.{ .FIFO_RDATA = byte });
}

fn combine_sda(master: hal.gpio.Pin, target: hal.gpio.Pin, feedback: hal.gpio.Pin) !void {
    // H2 TRM v1.2 §36.3.3.4. Either active-low input forces PWM0A low
    // through a cycle-by-cycle fault. TEZ otherwise drives it high.
    // Four XTAL ticks per cycle gives 125 ns refresh including when a
    // fault releases, plus the APB and PWM input synchronizer latency.
    hal.system.enable_clocks_and_release_reset(.{ .mcpwm = true });
    hal.system.peripheral_reset(.{ .mcpwm = true });
    PCR.PWM_CLK_CONF.modify(.{ .PWM_CLKM_EN = 1, .PWM_CLKM_SEL = 0, .PWM_DIV_NUM = 0 });
    for ([_]hal.gpio.Pin{ master, target }) |pin| {
        pin.put(1);
        pin.apply(.{ .input_enable = true, .output_enable = true, .open_drain = true, .pull = .up });
    }
    // ESP-IDF v6.1.1 soc/esp32h2/include/soc/gpio_sig_map.h.
    master.connect_input_to_peripheral(.{ .signal = .pwm0_f0 });
    target.connect_input_to_peripheral(.{ .signal = .pwm0_f1 });
    feedback.apply(.{ .input_enable = true, .output_enable = true });
    feedback.connect_peripheral_to_output(.{ .signal = .pwm0_out0a });
    PWM.CLK_CFG.write(.{ .CLK_PRESCALE = 0 });
    PWM.UPDATE_CFG.modify(.{ .GLOBAL_UP_EN = 1, .OP0_UP_EN = 1 });
    PWM.TIMER0_CFG0.write(.{ .TIMER0_PRESCALE = 0, .TIMER0_PERIOD = 3, .TIMER0_PERIOD_UPMETHOD = 0 });
    PWM.OPERATOR_TIMERSEL.modify(.{ .OPERATOR0_TIMERSEL = 0 });
    PWM.GEN0_CFG0.write(.{ .GEN0_CFG_UPMETHOD = 0 });
    PWM.GEN0_A.write(.{ .UTEZ = 2 });
    PWM.DT0_CFG.write(.{ .DB0_A_OUTBYPASS = 1, .DB0_B_OUTBYPASS = 1 });
    PWM.FAULT_DETECT.write(.{ .F0_POLE = 0, .F1_POLE = 0, .F0_EN = 1, .F1_EN = 1 });
    PWM.FH0_CFG0.write(.{ .TZ0_F0_CBC = 1, .TZ0_F1_CBC = 1, .TZ0_A_CBC_U = 1 });
    PWM.FH0_CFG1.write(.{ .TZ0_CBCPULSE = 1 });
    PWM.UPDATE_CFG.modify_one("GLOBAL_FORCE_UP", 1);
    PWM.UPDATE_CFG.modify_one("GLOBAL_FORCE_UP", 0);
    PWM.TIMER0_CFG1.write(.{ .TIMER0_MOD = 1, .TIMER0_START = 2 });

    // Exercise each contributor, overlapping assertions and release.
    for ([_]u2{ 3, 1, 0, 2, 3 }) |levels| {
        master.put(@truncate(levels));
        target.put(@truncate(levels >> 1));
        hal.time.sleep_us(3);
        if (feedback.read() != @intFromBool(levels == 3)) return error.BadSdaFeedback;
    }
}

fn start_counters(sda: hal.gpio.Pin, scl: hal.gpio.Pin, clear_clock: ?hal.gpio.Pin) void {
    // ESP-IDF v6.1.1 soc/esp32h2/include/soc/gpio_sig_map.h:
    // PCNT_SIG_CH0_IN0_IDX and PCNT_CTRL_CH0_IN0_IDX. H2 TRM v1.2
    // §32.2: positive edges increment, low control inhibits.
    hal.system.enable_clocks_and_release_reset(.{ .pcnt = true });
    hal.system.peripheral_reset(.{ .pcnt = true });
    PCNT.CTRL.modify(.{ .CLK_EN = 1, .PULSE_CNT_RST_U0 = 1, .CNT_PAUSE_U0 = 1 });
    sda.connect_input_to_peripheral(.{ .signal = .pcnt_sig_ch0_in0 });
    scl.connect_input_to_peripheral(.{ .signal = .pcnt_ctrl_ch0_in0 });
    PCNT.U0_CONF0.modify(.{ .CH0_POS_MODE_U = 1, .CH0_LCTRL_MODE_U = 2, .CH0_HCTRL_MODE_U = 0 });
    PCNT.U0_CONF2.write(.{ .CNT_H_LIM_U = 32767, .CNT_L_LIM_U = 0x8000 });
    if (clear_clock) |pin| {
        PCNT.CTRL.modify(.{ .PULSE_CNT_RST_U1 = 1, .CNT_PAUSE_U1 = 1 });
        pin.connect_input_to_peripheral(.{ .signal = .pcnt_sig_ch0_in1 });
        PCNT.U1_CONF0.modify(.{ .CH0_POS_MODE_U = 1 });
        PCNT.U1_CONF2.write(.{ .CNT_H_LIM_U = 32767, .CNT_L_LIM_U = 0x8000 });
        // Count the recovery rising edges with target SDA still low.
        PCNT.CTRL.modify(.{ .PULSE_CNT_RST_U2 = 1, .CNT_PAUSE_U2 = 1 });
        pin.connect_input_to_peripheral(.{ .signal = .pcnt_sig_ch0_in2 });
        target_data.connect_input_to_peripheral(.{ .signal = .pcnt_ctrl_ch0_in2 });
        PCNT.U2_CONF0.modify(.{ .CH0_POS_MODE_U = 1, .CH0_LCTRL_MODE_U = 0, .CH0_HCTRL_MODE_U = 2 });
        PCNT.U2_CONF2.write(.{ .CNT_H_LIM_U = 32767, .CNT_L_LIM_U = 0x8000 });
        // H2 TRM v1.2 §32.2. Count target SDA rising only while the
        // peripheral mirror is low. GPIO STOP leaves the mirror high.
        PCNT.CTRL.modify(.{ .PULSE_CNT_RST_U3 = 1, .CNT_PAUSE_U3 = 1 });
        target_data.connect_input_to_peripheral(.{ .signal = .pcnt_sig_ch0_in3 });
        pin.connect_input_to_peripheral(.{ .signal = .pcnt_ctrl_ch0_in3 });
        PCNT.U3_CONF0.modify(.{ .CH0_POS_MODE_U = 1, .CH0_LCTRL_MODE_U = 0, .CH0_HCTRL_MODE_U = 2 });
        PCNT.U3_CONF2.write(.{ .CNT_H_LIM_U = 32767, .CNT_L_LIM_U = 0x8000 });
        PCNT.CTRL.modify(.{
            .PULSE_CNT_RST_U1 = 0,
            .CNT_PAUSE_U1 = 0,
            .PULSE_CNT_RST_U2 = 0,
            .CNT_PAUSE_U2 = 0,
            .PULSE_CNT_RST_U3 = 0,
            .CNT_PAUSE_U3 = 0,
        });
    }
    PCNT.CTRL.modify(.{ .PULSE_CNT_RST_U0 = 0, .CNT_PAUSE_U0 = 0 });
}

fn stop_count() u16 {
    return PCNT.U0_CNT.read().PULSE_CNT_U;
}

fn expect_target_data(target: hal.i2c.I2C, evidence: *Evidence) !void {
    try evidence.expect("target_rx_fifo_bytes", target.regs.SR.read().RXFIFO_CNT, write_data.len, error.WrongTargetLength);
    for (write_data) |byte| {
        try evidence.expect("target_rx_byte", target.regs.DATA.read().FIFO_RDATA, byte, error.WrongTargetData);
    }
}

fn exchange(bus: hal.i2c.I2C, target: hal.i2c.I2C, evidence: *Evidence) !void {
    selftest.Capture.start(bus_clock);
    {
        defer selftest.Capture.stop();
        evidence.phase = .transfer_write;
        try bus.write_blocking(target_address, &write_data, timeout);
        try expect_target_data(target, evidence);
        evidence.phase = .transfer_scl;
        const captured = try selftest.Capture.read();
        try captured.expect_period(10, 8, "transfer_scl", &evidence.timing);
    }

    evidence.phase = .repeated_start;
    start_counters(combined_data, bus_clock, null);
    evidence.counts_active = true;
    defer {
        evidence.counts_active = false;
        hal.system.peripheral_reset_set(.{ .pcnt = true });
    }
    errdefer evidence.record(bus, target);
    var got: [read_data.len]u8 = @splat(0);
    try bus.write_then_read_blocking(target_address, &write_data, &got, timeout);
    try expect_target_data(target, evidence);
    for (got, read_data) |actual, expected| {
        try evidence.expect("master_rx_byte", actual, expected, error.WrongReadData);
    }
    // Two separate transfers would emit two STOPs. Require exactly one.
    try evidence.expect("stops", stop_count(), 1, error.ExpectedRepeatedStart);
}

fn expect_probe_error(bus: hal.i2c.I2C, addr: hal.i2c.Address, expected: hal.i2c.Error) !void {
    bus.write_blocking(addr, &.{}, timeout) catch |err| {
        if (err == expected) return;
        return err;
    };
    return error.UnexpectedAcknowledge;
}

fn check_clock_hold(bus: hal.i2c.I2C, target: hal.i2c.I2C, evidence: *Evidence) !void {
    // The same addressed probe must succeed on either side of the hold.
    evidence.phase = .hold_control_before;
    try bus.write_blocking(target_address, &.{}, timeout);
    {
        const route = bus_clock.get_output_routing();
        defer bus_clock.restore_output_routing(route);
        errdefer evidence.record(bus, target);
        // Keep SCL low even through error cleanup. The driver's automatic
        // recovery can time out while the fixture is deliberately holding it.
        evidence.phase = .hold_probe;
        bus_clock.put(1);
        bus_clock.connect_peripheral_to_output(.{ .signal = .gpio, .invert = true });
        hal.time.sleep_us(2);
        if (bus_clock.read() != 0) return error.ClockNotHeld;
        std.log.info("SELFTEST i2c held-clock probe: automatic recovery may time out while SCL is forced low", .{});
        try expect_probe_error(bus, target_address, error.Timeout);
        if (bus_clock.read() != 0) return error.ClockHoldReleasedEarly;
    }
    evidence.phase = .hold_control_after;
    try bus.write_blocking(target_address, &.{}, timeout);
}

fn start_interrupted_read(bus: hal.i2c.I2C, target: hal.i2c.I2C, evidence: *Evidence) !void {
    const sda_route = master_data.get_output_routing();
    const scl_route = bus_clock.get_output_routing();
    defer {
        master_data.restore_output_routing(sda_route);
        bus_clock.restore_output_routing(scl_route);
    }
    errdefer evidence.record(bus, target);

    // H2 TRM v1.2 §§30.1, 30.5.5.1. Start from idle and send a read
    // address so the acknowledged target drives the first data bit.
    evidence.phase = .recovery_idle;
    master_data.put(1);
    bus_clock.put(1);
    master_data.connect_peripheral_to_output(.{ .signal = .gpio });
    bus_clock.connect_peripheral_to_output(.{ .signal = .gpio });
    hal.time.sleep_us(6);
    if (combined_data.read() != 1 or bus_clock.read() != 1 or mirror_clock.read() != 1)
        return error.RecoveryBusNotIdle;
    hal.time.sleep_us(6);
    if (combined_data.read() != 1 or bus_clock.read() != 1) return error.RecoveryBusNotIdle;

    evidence.phase = .recovery_address;
    master_data.put(0);
    hal.time.sleep_us(6);
    if (combined_data.read() != 0 or bus_clock.read() != 1) return error.RecoveryStartMissing;
    bus_clock.put(0);
    const read_address: u8 = (address << 1) | 1;
    for (0..8) |bit| {
        hal.time.sleep_us(6);
        master_data.put(@truncate(read_address >> @as(u3, @intCast(7 - bit))));
        hal.time.sleep_us(6);
        bus_clock.put(1);
        hal.time.sleep_us(6);
        if (bus_clock.read() != 1) return error.RecoveryClockHeld;
        bus_clock.put(0);
    }
    hal.time.sleep_us(6);
    master_data.put(1);
    hal.time.sleep_us(6);
    bus_clock.put(1);
    hal.time.sleep_us(6);
    if (bus_clock.read() != 1 or master_data.read() != 1 or target_data.read() != 0 or combined_data.read() != 0 or
        target.regs.SR.read().SLAVE_ADDRESSED == 0)
        return error.RecoveryAddressNotAcknowledged;

    // Leave the address ACK high. The first recovery falling edge begins
    // the zero byte, so all eight data clocks are inside the capture.
    // The ninth clock must sample the NACK before STOP.
}

fn check_recovery(bus: hal.i2c.I2C, target: hal.i2c.I2C, target_index: u1, evidence: *Evidence, hold_until_ninth: bool) !void {
    evidence.phase = .recovery_idle;
    prepare_target(target_index, target, &recovery_data);
    const target_route = target_data.get_output_routing();
    defer target_data.restore_output_routing(target_route);
    defer if (hold_until_ninth) target_data.put(1);
    try start_interrupted_read(bus, target, evidence);
    evidence.phase = .recovery_arm;
    if (hold_until_ninth) {
        target_data.put(0);
        target_data.connect_peripheral_to_output(.{ .signal = .gpio });
    }
    hal.time.sleep_us(6);
    if (mirror_clock.read() != 1 or bus_clock.read() != 1 or master_data.read() != 1 or
        target_data.read() != 0 or combined_data.read() != 0 or
        (!hold_until_ninth and target.regs.SR.read().SLAVE_ADDRESSED == 0))
        return error.InvalidRecoveryStart;

    // The mirror sees only the peripheral clocks. Count target SDA release
    // in that window and count the later GPIO STOP separately on the bus.
    start_counters(combined_data, bus_clock, mirror_clock);
    evidence.counts_active = true;
    defer {
        evidence.counts_active = false;
        hal.system.peripheral_reset_set(.{ .pcnt = true });
    }
    selftest.Capture.start(mirror_clock);
    defer selftest.Capture.stop();
    errdefer evidence.record(bus, target);
    evidence.phase = .recovery_pulses;
    if (hold_until_ninth) {
        // GPIO status is a level interrupt even for an edge trigger
        // (H2 TRM v1.2 §§6.4, 9). Only mirror edges can release the fixture.
        irq.set_type(.interrupt1, .level);
        irq.set_priority(.interrupt1, .highest);
        irq.map(.gpio, .interrupt1);
        mirror_clock.clear_interrupt();
        mirror_clock.set_interrupt_type(.falling_edge);
        mirror_clock.set_interrupt_enabled(true);
        irq.enable(.interrupt1);
        defer {
            irq.disable(.interrupt1);
            irq.map(.gpio, null);
            mirror_clock.set_interrupt_enabled(false);
            mirror_clock.set_interrupt_type(.disabled);
            mirror_clock.clear_interrupt();
        }
        try bus.recover_bus();
    } else {
        try bus.recover_bus();
    }
    const captured = try selftest.Capture.read();
    evidence.capture_pulses = captured.len;
    var low_pulses: usize = 0;
    for (captured.pulses[0..captured.len]) |pulse| low_pulses += @intFromBool(pulse.level == 0);
    evidence.capture_low_pulses = low_pulses;
    const rises = PCNT.U1_CNT.read().PULSE_CNT_U;
    const held = PCNT.U2_CNT.read().PULSE_CNT_U;
    const releases = PCNT.U3_CNT.read().PULSE_CNT_U;
    try evidence.expect("clear_clock_rises", rises, recovery_clocks, error.WrongRecoveryClockCount);
    try evidence.expect("clear_clock_falls", @intCast(low_pulses), recovery_clocks, error.WrongRecoveryClockCount);
    try evidence.expect("clocks_with_target_sda_low", held, recovery_clocks - 1, error.WrongTargetReleaseClock);
    try evidence.expect("target_sda_released", releases, 1, error.TargetSdaHeld);
    evidence.phase = .recovery_scl;
    // RX measures edge-to-edge intervals. The final high is idle, so it
    // has no terminating edge and contributes no full period.
    try captured.expect_period(10, recovery_clocks - 1, "bus_clear_scl", &evidence.timing);
    evidence.phase = .recovery_stop;
    const target_status = target.regs.SR.read();
    try evidence.expect("stops", stop_count(), 1, error.WrongRecoveryStopCount);
    if (target_status.BUS_BUSY != 0 or combined_data.read() != 1 or bus_clock.read() != 1)
        return error.BusStillBusy;
    target_data.restore_output_routing(target_route);
    evidence.phase = .recovery_probe;
    try bus.write_blocking(target_address, &.{}, timeout);
    std.log.info("SELFTEST i2c recovery i2c{d} {s}: clear_rises={d} clear_falls={d} held_rises={d} target_releases={d} stops=1", .{
        target_index ^ 1, if (hold_until_ninth) "ninth_clock_hold" else "interrupted_read", rises, low_pulses, held, releases,
    });
}

fn check(index: u1, evidence: *Evidence, hold_until_ninth: bool) !void {
    const target_index = index ^ 1;
    var bus = hal.i2c.instance.num(index);
    const target = hal.i2c.instance.num(target_index);
    defer {
        for (selftest.pads[0..5]) |pin| pin.apply(.{});
        hal.system.peripheral_reset_set(.{ .i2c_ext0 = true, .i2c_ext1 = true, .mcpwm = true });
    }
    // Keep both APB register banks readable for snapshots during setup.
    hal.system.enable_clocks_and_release_reset(.{ .i2c_ext0 = true, .i2c_ext1 = true });
    errdefer evidence.record(bus, target);

    // Both controllers see the same wired-AND equivalent, including the
    // master's own bits and the target's ACK/data. PCR resets in recovery
    // leave these GPIO matrix routes and the combiner running.
    try combine_sda(master_data, target_data, combined_data);
    bus.connect_pins(.{ .sda = master_data, .scl = bus_clock });
    combined_data.connect_input_to_peripheral(.{ .signal = if (index == 0) .i2cext0_sda else .i2cext1_sda });
    evidence.phase = .master_init;
    try bus.apply(100_000);
    combined_data.connect_input_to_peripheral(.{ .signal = if (target_index == 0) .i2cext0_sda else .i2cext1_sda });
    bus_clock.connect_input_to_peripheral(.{ .signal = if (target_index == 0) .i2cext0_scl else .i2cext1_scl });
    prepare_target(target_index, target, &read_data);
    target_data.connect_peripheral_to_output(.{ .signal = if (target_index == 0) .i2cext0_sda else .i2cext1_sda });

    mirror_clock.apply(.{ .input_enable = true, .output_enable = true, .open_drain = true, .pull = .up });
    mirror_clock.connect_peripheral_to_output(.{ .signal = if (index == 0) .i2cext0_scl else .i2cext1_scl });
    try exchange(bus, target, evidence);
    evidence.phase = .nack_probe;
    try expect_probe_error(bus, @fromBackingInt(@as(u7, address + 1)), error.NoAcknowledge);
    try check_clock_hold(bus, target, evidence);
    try check_recovery(bus, target, target_index, evidence, hold_until_ninth);
}

fn run_direction(comptime name: []const u8, index: u1, buffer: []u8, hold_until_ninth: bool) selftest.Result {
    var evidence: Evidence = .{};
    var result = selftest.run(name, check(index, &evidence, hold_until_ninth));
    result.timing = evidence.timing;
    if (evidence.snapshot) |snapshot| {
        result.details = std.fmt.bufPrint(buffer, "phase={s} scl={d} master_sda={d} target_sda={d} sda={d} mirror_scl={d} master_sr=0x{X} master_int_raw=0x{X} master_ctr=0x{X} master_scl_sp_conf=0x{X} target_sr=0x{X} target_int_raw=0x{X} target_ctr=0x{X} stops={?d} clear_rises={?d} held_rises={?d} rmt_pulses={?d} rmt_lows={?d} target_releases={?d}", .{
            @tagName(evidence.phase), snapshot.gpio[0],        snapshot.gpio[1],    snapshot.gpio[2],            snapshot.gpio[3],        snapshot.gpio[4],
            snapshot.master_sr,       snapshot.master_int_raw, snapshot.master_ctr, snapshot.master_scl_sp_conf, snapshot.target_sr,      snapshot.target_int_raw,
            snapshot.target_ctr,      snapshot.stops,          snapshot.clocks,     snapshot.held_clocks,        evidence.capture_pulses, evidence.capture_low_pulses,
            snapshot.target_releases,
        }) catch "I2C diagnostic buffer too short";
        if (evidence.comparison) |comparison| {
            const end = result.details.len;
            if (std.fmt.bufPrint(buffer[end..], " {s}_measured={d} expected={d}", .{
                comparison.name, comparison.measured, comparison.expected,
            })) |measurement| {
                result.details = buffer[0 .. end + measurement.len];
            } else |_| {
                result.details = "I2C diagnostic buffer too short";
            }
        }
    }
    return result;
}

pub fn main() void {
    irq.enable_interrupts();
    hal.time.sleep_ms(1500);
    var diagnostics: [4][448]u8 = undefined;
    selftest.report("i2c", &.{
        run_direction("i2c0_interrupted_read", 0, &diagnostics[0], false),
        run_direction("i2c1_interrupted_read", 1, &diagnostics[1], false),
        run_direction("i2c0_ninth_clock_hold", 0, &diagnostics[2], true),
        run_direction("i2c1_ninth_clock_hold", 1, &diagnostics[3], true),
    });
}
