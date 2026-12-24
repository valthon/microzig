//! QT Py CH32V203 internal ADC bench. Send a byte over CDC to run.
const microzig = @import("microzig");
const bench = @import("adc_bench");
const usb = @import("usb_cdc.zig");
const hal = microzig.hal;
const adc = hal.adc;
const ADC = adc.Adc(.adc1);
const regs = microzig.chip.peripherals.ADC1;
const timeout: microzig.drivers.time.Duration = .from_ms(10);
const channels: []const adc.Channel = &.{ .vrefint, .temperature };

pub const panic = microzig.panic;
pub const ch32v_usb_serial = microzig.board.selftest_serial_string;
pub const ch32v_usbd = usb.ch32v_usbd;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{ .hal = .{ .timebase = .systick } };

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    microzig.board.init();
    usb.usb_dev.init();
    while (true) {
        if (!usb.command_received()) continue;
        for ([_]bool{ false, true }) |offset| {
            usb.usb_cdc_write("ADC SDK offset={} VDDA={} mV ambient={} C\r\n", .{ offset, bench.vdda_mv, bench.ambient_c });
            conversions(offset) catch |err| usb.usb_cdc_write("FAIL ADC conversions: {s}\r\n", .{@errorName(err)});
        }
        measure_settle() catch |err| usb.usb_cdc_write("FAIL TSVREFE sweep: {s}\r\n", .{@errorName(err)});
        continuous() catch |err| usb.usb_cdc_write("FAIL ADC continuous: {s}\r\n", .{@errorName(err)});
        shortest_read() catch |err| usb.usb_cdc_write("FAIL ADC shortest read: {s}\r\n", .{@errorName(err)});
        usb.usb_cdc_write("ADC bench complete. Send a byte to repeat.\r\n", .{});
    }
}

fn shortest_read() !void {
    // QT Py A3 is PA0 (ADC_IN0). The pin can float because this measures
    // completion, and places no limits on the returned voltage.
    const pin = microzig.board.pins.a3;
    pin.enable_clock();
    pin.set_input_mode(.analog);
    var input = try ADC.init(.{ .sample_time = .c1_5, .sdk_offset = false });
    defer input.deinit();
    const uptime = hal.time.get_time_since_boot().to_us();
    const sample = try input.read(.in0, timeout);
    usb.usb_cdc_write("PASS ADC shortest read: code={} uptime={} us\r\n", .{ sample, uptime });
}

fn millivolts(sample: u16) i32 {
    return @intCast((@as(u32, sample) * bench.vdda_mv + 2048) / 4096);
}

fn vref_in_range(mv: i32) bool {
    return mv >= 1170 and mv <= 1230; // DS V2.7 Table 4-5.
}

fn measurements(comptime name: []const u8, values: [2]u16) void {
    const vref = millivolts(values[0]);
    const temp = adc.temperature_c(millivolts(values[1]));
    usb.usb_cdc_write("{s} " ++ name ++ " Vrefint={} mV (code {})\r\n", .{
        pass(vref_in_range(vref)), vref, values[0],
    });
    usb.usb_cdc_write("{s} " ++ name ++ " temperature={} C (code {}, sensor {} mV)\r\n", .{
        pass(@abs(@as(i64, temp) - bench.ambient_c) <= 12), temp, values[1], millivolts(values[1]),
    }); // DS V2.7 Table 4-30.
}

fn conversions(offset: bool) !void {
    var input = try ADC.init(.{ .sdk_offset = offset });
    defer input.deinit();
    input.enable_internal();

    const single = [2]u16{
        try input.read(.vrefint, timeout),
        try input.read(.temperature, timeout),
    };
    measurements("single", single);
    var scan: [2]u16 = undefined;
    try input.scan(.Ch1, channels, &scan, timeout);
    measurements("scan", scan);
    var probe: [2]u16 = @splat(0xa55a);
    const expired = input.scan(.Ch1, channels, &probe, .from_us(0));
    const refused = if (expired) |_| false else |err| err == error.Timeout;
    usb.usb_cdc_write("{s} expired ADC scan preserves the buffer\r\n", .{
        pass(refused and probe[0] == 0xa55a and probe[1] == 0xa55a),
    });
    try compare_dma_to_single(&input);
}

/// Single reads and DMA scans alternate, and the check compares their means.
/// On the QT Py bench, repeated single reads of one internal channel spread over
/// a few codes, so one sample cannot show agreement. A systematic disagreement
/// shows in the mean while that spread averages out.
fn compare_dma_to_single(input: *ADC) !void {
    const rounds = 32;
    var difference = [2]i32{ 0, 0 };
    var low = [2]u16{ 0xffff, 0xffff };
    var high = [2]u16{ 0, 0 };
    for (0..rounds) |round| {
        // Alternate the order so a steady drift adds nothing to the mean.
        var scan: [2]u16 = undefined;
        if (round % 2 == 1) try input.scan(.Ch1, channels, &scan, timeout);
        const single = [2]u16{
            try input.read(.vrefint, timeout),
            try input.read(.temperature, timeout),
        };
        if (round % 2 == 0) try input.scan(.Ch1, channels, &scan, timeout);
        for (0..2) |i| {
            difference[i] += @as(i32, scan[i]) - single[i];
            low[i] = @min(low[i], single[i]);
            high[i] = @max(high[i], single[i]);
        }
    }
    // Pass when the mean DMA-minus-single difference is within one code: a bench
    // allowance for the averaged spread, not a datasheet figure.
    usb.usb_cdc_write("{s} DMA vs single over {} pairs: mean difference Vrefint={}/{} temperature={}/{} code(s), limit=1; single range Vrefint={}..{} temperature={}..{}\r\n", .{
        pass(@abs(difference[0]) <= rounds and @abs(difference[1]) <= rounds),
        rounds,
        difference[0],
        rounds,
        difference[1],
        rounds,
        low[0],
        high[0],
        low[1],
        high[1],
    });
}

fn measure_settle() !void {
    var input = try ADC.init(.{ .sdk_offset = false });
    defer input.deinit();
    const waits = [_]u32{ 0, 1, 2, 5, 10, 20, 50 };
    var codes: [waits.len]u16 = undefined;
    var measured_ticks: [waits.len]u32 = undefined;
    const hclk = hal.time.tick_hz();
    const ticks_per_us = hclk / 1_000_000;

    // Bench-only raw conversion bypasses the HAL's provisional settle delay.
    // RM §12.3.3, §12.3.4 and §12.3.10–12: channel 17, 239.5 cycles,
    // one regular rank, software trigger. Every CTLR2 write changes a bit.
    regs.SAMPTR1_CHARGE1.write_raw(7 << 21);
    regs.RSQR1.write_raw(0);
    regs.RSQR3__CHANNEL.write_raw(17);
    regs.CTLR2.modify(.{ .EXTSEL = 7, .EXTTRIG = 1 });
    for (waits, &codes, &measured_ticks) |wait, *code, *ticks| {
        const result = try probe_settle(ticks_per_us * wait);
        code.* = result.code;
        ticks.* = result.ticks;
    }

    // Measure the settled spread on this board. This is a bench criterion,
    // not a datasheet settling or repeatability specification.
    const reference = codes[codes.len - 1];
    var low = reference;
    var high = reference;
    for (0..16) |_| {
        const repeated = try probe_settle(ticks_per_us * waits[waits.len - 1]);
        low = @min(low, repeated.code);
        high = @max(high, repeated.code);
    }
    const reference_valid = vref_in_range(millivolts(low)) and vref_in_range(millivolts(high));

    var first: ?usize = null;
    for (waits, measured_ticks, codes, 0..) |requested, ticks, code, i| {
        const mv = millivolts(code);
        const stable = reference_valid and vref_in_range(mv) and code >= low -| 1 and code <= high + 1;
        // The first stable step is the earliest one after which every step is
        // in range.
        if (stable) {
            if (first == null) first = i;
        } else first = null;
        // One sweep step is a single sample, so it is reported, not judged; the
        // verdict is the first stable step below.
        usb.usb_cdc_write("STEP TSVREFE nominal wait {} us (upper bound {} SysTick ticks) Vrefint={} mV code={} 50 us range={}..{} {s}\r\n", .{
            requested, ticks, mv, code, low, high, if (stable) "in range" else "outside",
        });
    }
    if (first) |i| {
        const limit_ticks = hal.systick_deadline.TickDeadline.from_us(0, .from_us(adc.internal_settle_us), hclk).budget;
        usb.usb_cdc_write("{s} TSVREFE first stable step={} us (upper bound {} ticks at {} ticks/us), provisional={} us\r\n", .{
            pass(measured_ticks[i] <= limit_ticks), waits[i], measured_ticks[i], ticks_per_us, adc.internal_settle_us,
        });
    } else usb.usb_cdc_write("FAIL TSVREFE no stable reading\r\n", .{});
}

const off_hold_us = 20_000;

fn probe_settle(wait_ticks: u32) !struct { code: u16, ticks: u32 } {
    // TSVREFE is already off here (reset by ADC.init, cleared at the end of
    // every probe). Hold it off before every step, the first included, so each
    // step starts from a discharged reference; a short gap could leave it
    // charged, and the step would then read as settled. Bench choice, not a
    // datasheet figure.
    hal.time.delay_us(off_hold_us);
    const deadline = hal.time.tick_deadline_after(timeout);
    regs.STATR.write_raw(hal.flag_clear.rw0(0x1f, 1 << 1));
    _ = regs.RDATAR_DR_ACT_DCG.raw;
    const measured = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        var enable = regs.CTLR2.read();
        enable.TSVREFE = 1;
        var trigger = enable;
        trigger.SWSTART = 1;
        const before_enable = hal.time.get_ticks();
        try deadline.check(hal.time.get_ticks());
        regs.CTLR2.write(enable);
        const enabled = hal.time.get_ticks();
        while (hal.time.get_ticks() -% enabled < wait_ticks) {}
        try deadline.check(hal.time.get_ticks());
        regs.CTLR2.write(trigger);
        break :blk hal.time.get_ticks() -% before_enable;
    };
    const Poll = struct {
        fn ready(_: void) error{}!bool {
            return regs.STATR.raw & (1 << 1) != 0;
        }
    };
    try hal.time.wait_until_ready({}, Poll.ready, deadline, hal.time.get_ticks, null);
    const code: u12 = @truncate(regs.RDATAR_DR_ACT_DCG.raw);
    regs.CTLR2.modify(.{ .TSVREFE = 0 });
    return .{ .code = code, .ticks = @intCast(measured) };
}

fn continuous() !void {
    var input = try ADC.init(.{});
    defer input.deinit();
    input.enable_internal();
    var ring: [4]u16 = @splat(0xffff);
    var stream = input.start_continuous(.Ch1, channels, &ring) catch |err| {
        usb.usb_cdc_write("FAIL continuous arm: {s}\r\n", .{@errorName(err)});
        return err;
    };

    const result = continuous_checks(&stream);
    input = stream.stop() catch |err| {
        input = try stream.stop();
        return err;
    };
    try result;
    usb.usb_cdc_write("{s} circular passes written: ring={any}\r\n", .{
        pass(ring[0] != 0xffff and ring[1] != 0xffff and ring[2] != 0xffff and ring[3] != 0xffff), ring,
    });
}

fn continuous_checks(stream: *adc.Continuous) !void {
    // At 48 MHz PCLK2 the ADC runs at 12 MHz. Two conversions at
    // (239.5+11) clocks are a 41.75 us pass (RM §12.2.2).
    const pass_us = 42;
    var out: [2]u16 = undefined;
    const until = hal.time.deadline_after(timeout);
    var no_data: u32 = 0;
    var overruns: u32 = 0;
    while (true) {
        until.check(hal.time.get_time_since_boot()) catch {
            const channel = hal.dma.Channel.Ch1;
            usb.usb_cdc_write("FAIL continuous latest: NoData={} Overrun={} remaining={} DMA_INTFR={x} ADC_STATR={x}\r\n", .{
                no_data, overruns, channel.get_remaining_count(), channel.get_regs().INTFR.raw, regs.STATR.raw,
            });
            return error.Timeout;
        };
        stream.latest(&out) catch |err| switch (err) {
            error.NoData => {
                no_data += 1;
                continue;
            },
            error.Overrun => {
                overruns += 1;
                continue;
            },
            else => return err,
        };
        break;
    }
    usb.usb_cdc_write("PASS continuous latest: Vrefint={} mV temperature={} C codes={any}\r\n", .{
        millivolts(out[0]), adc.temperature_c(millivolts(out[1])), out,
    });
    const Delays = struct {
        fn half() void {
            hal.time.delay_us(pass_us);
        }
        fn laps() void {
            hal.time.delay_us(6 * pass_us);
        }
    };
    try expect_overrun(stream, &out, Delays.half, pass_us);
    try expect_overrun(stream, &out, Delays.laps, 6 * pass_us);
}

fn expect_overrun(stream: *adc.Continuous, out: []u16, comptime delay: fn () void, us: u32) !void {
    const watched = stream.latest_after_copy(out, delay);
    if (watched) |_| {
        usb.usb_cdc_write("FAIL latest after {} us: accepted copy\r\n", .{us});
    } else |err| {
        if (err != error.Overrun) return err;
        usb.usb_cdc_write("PASS latest after {} us: {s}\r\n", .{ us, @errorName(err) });
    }
}

fn pass(ok: bool) []const u8 {
    return if (ok) "PASS" else "FAIL";
}
