//! No-wire TWAI qualification on the Waveshare ESP32-S31-Zero.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const twai = hal.twai;
const irq = microzig.cpu.interrupt;
const time = microzig.drivers.time;
const alarm = hal.systimer.alarm(2);
const Lease = hal.clocks.PeripheralLease;

pub const Result = struct {
    passed: bool = false,
    stage: []const u8 = "admission",
    seen: []const u8 = "-",
    cleanup: []const u8 = "-",
};

var competing: Lease = .{};
var probe_bank: u1 = 0;
var injected: bool = false;
var alarm_ticks: u32 = 0;
var inject_error: ?LeaseError = null;
const LeaseError = hal.clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate };

fn arm_alarm() void {
    alarm.set_target(hal.systimer.unit(0).read() + 25 * hal.systimer.ticks_per_us());
}

pub fn alarm_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    arm_alarm();
    alarm.clear_interrupt();
    @as(*volatile u32, &alarm_ticks).* +%= 1;
    const index = @as(*volatile u1, &probe_bank).*;
    if (index == 0) {
        const clock = p.HP_SYS_CLKRST.TWAI0_CTRL0.read();
        if (clock.REG_TWAI0_APB_CLK_EN == 0 or clock.REG_TWAI0_CLK_EN == 0 or clock.REG_TWAI0_RST_EN != 0) return;
    } else {
        const clock = p.HP_SYS_CLKRST.TWAI1_CTRL0.read();
        if (clock.REG_TWAI1_APB_CLK_EN == 0 or clock.REG_TWAI1_CLK_EN == 0 or clock.REG_TWAI1_RST_EN != 0) return;
    }
    const regs = if (index == 0) p.TWAI0 else p.TWAI1;
    if (regs.MODE_SETTINGS.read().ENA == 0) return;
    alarm.set_enabled(false);
    alarm.set_interrupt_enabled(false);
    competing.claim(if (index == 0) .twai0 else .twai1, .xtal) catch |err| {
        @as(*volatile ?LeaseError, &inject_error).* = err;
        return;
    };
    const signal = if (index == 0) hal.gpio.signals.input.twai0_rx else hal.gpio.signals.input.twai1_rx;
    hal.gpio.connect_constant_to_peripheral(signal, 0);
    @as(*volatile bool, &injected).* = true;
}

fn deadline(us: u32) time.Deadline {
    return hal.time.deadline_from(hal.time.get_time_since_boot(), .from_us(us));
}

fn refused(expected: twai.Error, result: twai.Error!void) !void {
    if (result) |_| return error.WrongAdmission else |err| {
        if (err != expected) return err;
    }
}

const frame: twai.Frame = .{
    .id = .{ .standard = 0x321 },
    .dlc = 8,
    .data = .{ 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0 },
};
const marker: twai.Frame = .{ .id = .{ .standard = 0x77a }, .dlc = 1, .data = .{ 0x5a, 0, 0, 0, 0, 0, 0, 0 } };

pub fn Checks(comptime index: u1) type {
    const Can = twai.Instance(index).Controller;
    const regs = if (index == 0) p.TWAI0 else p.TWAI1;
    // Waveshare ESP32-S31-Zero schematic rev. 8feb078e, p. 1.
    const pin: u3 = if (index == 0) 2 else 3;
    const pad = hal.gpio.num(pin);
    const mux = if (index == 0) &p.IO_MUX.GPIO2 else &p.IO_MUX.GPIO3;
    const ctrl = if (index == 0) &p.GPIO.PIN2 else &p.GPIO.PIN3;
    const selector = if (index == 0) &p.GPIO.FUNC80_IN_SEL_CFG else &p.GPIO.FUNC81_IN_SEL_CFG;
    const bit = @as(u32, 1) << pin;
    const other_peripheral: hal.clocks.Peripheral = if (index == 0) .twai1 else .twai0;
    return struct {
        var can: Can = .{};

        const PadState = struct {
            iomux: u32,
            pin_ctrl: u32,
            route: hal.gpio.Pin.OutputRouting,
            lp: bool,
            oe: bool,
            out: u1,
            input: u32,

            fn save() PadState {
                return .{
                    .iomux = mux.raw,
                    .pin_ctrl = ctrl.raw,
                    .route = pad.get_output_routing(),
                    .lp = p.LP_SYS.PADCTRL.read().PAD_MUX_SEL & bit != 0,
                    .oe = p.GPIO.ENABLE.raw & bit != 0,
                    .out = @truncate(p.GPIO.OUT.raw >> pin),
                    .input = selector.raw,
                };
            }

            fn restore(state: PadState) void {
                pad.set_output_enabled(false);
                pad.put(state.out);
                mux.write_raw(state.iomux);
                ctrl.write_raw(state.pin_ctrl);
                selector.write_raw(state.input);
                set_lp(state.lp);
                pad.restore_output_routing(state.route);
                pad.set_output_enabled(state.oe);
            }
        };

        fn set_lp(enabled: bool) void {
            const mask: u8 = @intCast(bit);
            const old = p.LP_SYS.PADCTRL.read().PAD_MUX_SEL;
            p.LP_SYS.PADCTRL.modify_one("PAD_MUX_SEL", if (enabled) old | mask else old & ~mask);
        }

        fn config(filter: twai.Filter) !twai.Config {
            return .{ .tx = pad, .rx = pad, .mode = .self_test, .timing = try .init(hal.clocks.xtal_hz, .kbps125), .filter = filter };
        }

        fn roundtrip(sent: twai.Frame) !void {
            try can.transmit(sent, true, deadline(20_000));
            const received = try can.receive(deadline(20_000));
            if (!std.meta.eql(sent, received)) return error.FrameMismatch;
        }

        fn empty() !void {
            const rx = regs.RX_STATUS_RX_SETTINGS.read();
            if (rx.RXFRC != 0 or rx.RXMOF != 0 or regs.STATUS.read().DOR != 0) return error.DirtyFifo;
        }

        fn expect_rx_error(expected: twai.Error) !void {
            if (can.receive(deadline(200))) |_| return error.UnexpectedFrame else |err| {
                if (err != expected) return err;
            }
        }

        fn flush() !void {
            try can.clear_receive();
            try empty();
            try roundtrip(marker);
        }

        fn fill_rx() !void {
            // ESP-IDF v6.1.1 twaifd_struct.h: 6 words per full classical record.
            for (0..22) |_| try can.transmit(frame, true, deadline(20_000));
            try expect_rx_error(error.Overrun);
        }

        fn expect_filter(sent: twai.Frame, expected: bool) !void {
            try can.transmit(sent, true, deadline(20_000));
            if (expected) {
                const received = try can.receive(deadline(20_000));
                if (!std.meta.eql(sent, received)) return error.FrameMismatch;
            } else try empty();
        }

        fn stop_release() !void {
            try can.stop(deadline(20_000));
            try can.deinit(.no_deadline);
        }

        fn wait_tx_active() !void {
            const until = deadline(2_000);
            for (0..32_000) |_| {
                if (regs.TX_STATUS.read().TXTB0_STATE == 2) return;
                if (until.is_reached_by(hal.time.get_time_since_boot())) break;
            }
            return error.NoLiveTransmit;
        }

        fn exercise(result: *Result, saved: PadState) !void {
            result.stage = "claim";
            var duplicate: Can = .{};
            const Other = twai.Instance(1 - index).Controller;
            var other: Other = .{};
            const all = try config(.accept_all);
            const clock = if (index == 0) &p.HP_SYS_CLKRST.TWAI0_CTRL0 else &p.HP_SYS_CLKRST.TWAI1_CTRL0;
            const clock_before = clock.raw;
            try refused(error.Timeout, can.init(all, .init_absolute(.from_us(0))));
            if (clock.raw != clock_before or !std.meta.eql(saved, PadState.save())) return error.AdmissionWrote;
            var wrong_rate = all;
            wrong_rate.timing.source_hz /= 2;
            try refused(error.UnsupportedRate, can.init(wrong_rate, deadline(20_000)));
            if (clock.raw != clock_before or !std.meta.eql(saved, PadState.save())) return error.AdmissionWrote;
            try can.init(all, deadline(20_000));
            try refused(error.Busy, duplicate.init(all, deadline(20_000)));
            try refused(error.Busy, other.init(all, deadline(20_000)));
            try duplicate.deinit(.no_deadline);
            try refused(error.Unavailable, duplicate.start_transmit(frame, true));

            result.stage = "loopback";
            try roundtrip(frame);
            try roundtrip(.{ .id = .{ .extended = 0x12345678 }, .dlc = frame.dlc, .data = frame.data });
            try roundtrip(.{ .id = .{ .standard = 0x123 }, .rtr = true, .dlc = 15 });
            if ((try can.error_counters()).bus_off) return error.UnexpectedBusOff;
            try can.recover(.no_deadline);
            const tx_status = regs.TX_STATUS.raw;
            try refused(error.Timeout, can.transmit(frame, true, .init_absolute(.from_us(0))));
            if (regs.TX_STATUS.raw != tx_status) return error.AdmissionWrote;
            try refused(error.NotTransmitting, can.poll_transmit());

            result.stage = "flush_empty_queued";
            try flush();
            try can.transmit(frame, true, deadline(20_000));
            try flush();

            result.stage = "flush_partial";
            try can.transmit(frame, true, deadline(20_000));
            _ = regs.RX_DATA.raw;
            try expect_rx_error(error.AlignmentLost);
            try flush();

            result.stage = "flush_overrun";
            try fill_rx();
            try flush();
            try fill_rx();
            try flush();

            result.stage = "flush_live_tx";
            try can.transmit(marker, true, deadline(20_000));
            try can.start_transmit(frame, true);
            try wait_tx_active();
            try can.clear_receive();
            try refused(error.Timeout, can.wait_transmit(.init_absolute(.from_us(0))));
            try refused(error.Busy, can.stop(deadline(20_000)));
            try can.wait_transmit(deadline(20_000));
            if (regs.RX_STATUS_RX_SETTINGS.read().RXFRC != 0) {
                const received = try can.receive(deadline(20_000));
                if (!std.meta.eql(frame, received)) return error.FrameMismatch;
            }
            try empty();
            try roundtrip(marker);

            result.stage = "abort_reuse";
            try can.start_transmit(frame, true);
            try can.abort_transmit();
            try can.abort_transmit();
            can.wait_transmit(deadline(20_000)) catch |err| if (err != error.Aborted) return err;
            try refused(error.NotTransmitting, can.poll_transmit());
            try can.clear_receive();
            try roundtrip(marker);

            result.stage = "reset_peer";
            {
                var lease: Lease = .{};
                try lease.claim(other_peripheral, .xtal);
                defer lease.deinit() catch |err| {
                    result.cleanup = @errorName(err);
                };
                try can.start_transmit(frame, true);
                try wait_tx_active();
                try lease.reset();
                if (regs.TX_STATUS.read().TXTB0_STATE != 2) return error.ResetDisturbedPeer;
            }
            try can.wait_transmit(deadline(20_000));
            if (!std.meta.eql(frame, try can.receive(deadline(20_000)))) return error.FrameMismatch;
            try roundtrip(marker);
            try stop_release();

            result.stage = "filter";
            const alias: twai.Frame = .{ .id = .{ .extended = 0x321 << 18 }, .rtr = true, .dlc = 8 };
            try can.init(try config(.standard(0x321)), deadline(20_000));
            try expect_filter(frame, true);
            try expect_filter(alias, false);
            try expect_filter(marker, false);
            try stop_release();
            try can.init(try config(.extended(0x321 << 18)), deadline(20_000));
            try expect_filter(alias, true);
            try expect_filter(frame, false);
            try stop_release();
            try can.init(try config(.dual_standard(0x321, 0x77a)), deadline(20_000));
            try expect_filter(frame, true);
            try expect_filter(marker, true);
            try expect_filter(alias, false);
            try stop_release();
            if (!std.meta.eql(saved, PadState.save())) return error.PadNotRestored;

            result.stage = "failed_init_retry";
            var slow = all;
            slow.timing = .{ .source_hz = hal.clocks.xtal_hz, .brp = 255, .prop = 80, .ph1 = 60, .ph2 = 40, .sjw = 1 };
            try failed_init(slow);
            try refused(error.Busy, can.deinit(deadline(20_000)));
            try refused(error.Busy, duplicate.init(all, deadline(20_000)));
            try refused(error.Busy, other.init(all, deadline(20_000)));
            try competing.deinit();
            try can.deinit(deadline(20_000));
            if (!std.meta.eql(saved, PadState.save())) return error.PadNotRestored;
            try can.init(all, deadline(20_000));
            try roundtrip(marker);
            try stop_release();
        }

        fn failed_init(slow: twai.Config) !void {
            const result = attempt: {
                probe_bank = index;
                injected = false;
                alarm_ticks = 0;
                inject_error = null;
                const threshold = irq.get_priority_threshold();
                irq.set_priority_threshold(.zero);
                alarm.clear_interrupt();
                irq.clear_pending(.interrupt24);
                irq.set_type(.interrupt24, .level);
                irq.set_priority(.interrupt24, .lowest);
                irq.map(alarm.interrupt_source(), .interrupt24);
                irq.enable(.interrupt24);
                alarm.set_unit(.unit0);
                alarm.set_mode(.target);
                arm_alarm();
                alarm.set_interrupt_enabled(true);
                alarm.set_enabled(true);
                defer {
                    alarm.set_interrupt_enabled(false);
                    alarm.set_enabled(false);
                    alarm.clear_interrupt();
                    irq.disable(.interrupt24);
                    irq.map(alarm.interrupt_source(), null);
                    irq.clear_pending(.interrupt24);
                    irq.set_priority_threshold(threshold);
                }
                break :attempt can.init(slow, deadline(20_000));
            };
            if (@as(*volatile ?LeaseError, &inject_error).*) |err| return err;
            if (!@as(*volatile bool, &injected).*) {
                if (@as(*volatile u32, &alarm_ticks).* == 0) return error.AlarmSilent;
                try result;
                return error.InjectionMissed;
            }
            try refused(error.Busy, result);
        }

        pub fn run() Result {
            const before = PadState.save();
            pad.set_output_enabled(false);
            pad.connect_peripheral_to_output(.{ .signal = .gpio, .output_enable_signal_controlled_by_peripheral = true });
            set_lp(true);
            const saved = PadState.save();
            var result: Result = .{};
            exercise(&result, saved) catch |err| {
                result.seen = @errorName(err);
                competing.deinit() catch |cleanup| {
                    result.cleanup = @errorName(cleanup);
                };
                can.abort_transmit() catch |cleanup| switch (cleanup) {
                    error.NotTransmitting, error.Unavailable, error.Failed => {},
                    else => result.cleanup = @errorName(cleanup),
                };
                can.wait_transmit(deadline(20_000)) catch |cleanup| switch (cleanup) {
                    error.NotTransmitting, error.Unavailable, error.Aborted, error.BusOff, error.TxFailed, error.Failed => {},
                    else => result.cleanup = @errorName(cleanup),
                };
                can.stop(deadline(20_000)) catch |cleanup| switch (cleanup) {
                    error.Unavailable, error.Failed => {},
                    else => result.cleanup = @errorName(cleanup),
                };
                can.deinit(deadline(20_000)) catch |cleanup| {
                    result.cleanup = @errorName(cleanup);
                    return result;
                };
                before.restore();
                return result;
            };
            before.restore();
            result.passed = std.mem.eql(u8, result.cleanup, "-");
            return result;
        }
    };
}
