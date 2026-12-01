//! Drive ADC1_CH0 from its own pad. ESP32-H2 datasheet v1.3 §2.3.3
//! table 2-9 and H2 TRM v1.2 §40.5.2 map ADC1_CH0 to GPIO1.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const adc = hal.adc;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });
comptime {
    microzig.export_startup();
}

const pin = hal.gpio.num(1);
const SampleError = adc.Error || error{AttenuationReadback};

const Result = struct {
    low: adc.Sample,
    high: adc.Sample,
    midpoint: adc.Sample,
    low_again: adc.Sample,

    fn tracks_pad(self: Result) bool {
        return self.low.raw <= 200 and self.high.raw >= 2500 and self.low_again.raw <= 200;
    }

    fn maps_ground(self: Result) bool {
        const low = self.low.millivolts orelse return false;
        const low_again = self.low_again.millivolts orelse return false;
        return low >= 0 and low <= 150 and low_again >= 0 and low_again <= 150;
    }
};

fn read(converter: *const adc.Adc1, config: adc.Config) SampleError!adc.Sample {
    const sample = try converter.read(.gpio1, config);
    // H2 TRM v1.2 §§40.5.4, 40.5.6: the one-shot selector controls
    // the hardware attenuation. Sample readback checks each selector,
    // including the low ranges that can both clip on this fixture.
    const selected = microzig.chip.peripherals.APB_SARADC.ONETIME_SAMPLE.read().SARADC_ONETIME_ATTEN;
    if (selected != @backingInt(config.attenuation)) return error.AttenuationReadback;
    return sample;
}

fn drive(converter: *const adc.Adc1, level: u1, config: adc.Config) SampleError!adc.Sample {
    pin.put(level);
    hal.rom.delay_us(1000);
    return read(converter, config);
}

fn bias_midpoint(enabled: bool) void {
    // H2 TRM v1.2 §6.18.2 documents independent weak pull enable bits.
    // Datasheet v1.3 table 5-3 lists both pulls at 45 kΩ typical. With
    // the output disabled they bias the pad near half of its supply.
    const mux = &microzig.chip.peripherals.IO_MUX.GPIO1;
    if (enabled) {
        pin.set_output_enabled(false);
        mux.modify(.{ .FUN_WPU = 1, .FUN_WPD = 1 });
        hal.rom.delay_us(1000);
    } else {
        mux.modify(.{ .FUN_WPU = 0, .FUN_WPD = 0 });
        pin.set_output_enabled(true);
    }
}

fn midpoint(converter: *const adc.Adc1, config: adc.Config) SampleError!adc.Sample {
    bias_midpoint(true);
    defer bias_midpoint(false);
    return read(converter, config);
}

const GainProbe = struct {
    first: u12,
    attenuated: u12,
    last: u12,

    fn distinguishes(self: GainProbe) bool {
        const first: i32 = self.first;
        const last: i32 = self.last;
        return @abs(first - last) <= 100 and @min(first, last) - self.attenuated >= 500;
    }
};

fn probe_gain(converter: adc.Adc1) SampleError!GainProbe {
    // Hold the pad and the programmed hardware offset constant. A change in
    // factory offset codes or in software scaling cannot produce this gap.
    // H2 TRM v1.2 §40.5.6 describes the analog attenuation ratios.
    var fixed_offset = converter;
    fixed_offset.offset_codes = @splat(converter.offset_codes[0]);
    fixed_offset.calibration = null;

    bias_midpoint(true);
    defer bias_midpoint(false);
    return .{
        .first = (try read(&fixed_offset, .{ .attenuation = .db0 })).raw,
        .attenuated = (try read(&fixed_offset, .{ .attenuation = .db12 })).raw,
        .last = (try read(&fixed_offset, .{ .attenuation = .db0 })).raw,
    };
}

fn run(converter: *const adc.Adc1, attenuation: adc.Attenuation) SampleError!Result {
    const config: adc.Config = .{ .attenuation = attenuation };
    return .{
        .low = try drive(converter, 0, config),
        .high = try drive(converter, 1, config),
        .midpoint = try midpoint(converter, config),
        .low_again = try drive(converter, 0, config),
    };
}

fn gain_ok(results: []const Result) bool {
    if (results.len != 4) return false;
    for (results) |r| if (!r.tracks_pad()) return false;
    // H2 TRM v1.2 §40.5.6: the same input produces fewer raw counts
    // at greater attenuation. Require hardware differences at the two
    // higher settings even when both low settings saturate.
    const a0: u16 = results[0].midpoint.raw;
    const a1: u16 = results[1].midpoint.raw;
    const a2: u16 = results[2].midpoint.raw;
    const a3: u16 = results[3].midpoint.raw;
    return a0 + 100 >= a1 and a1 > a2 + 150 and a2 > a3 + 150 and a3 > 500 and
        @as(u16, results[3].high.raw) > a3 + 500;
}

fn calibration_ok(results: []const Result) bool {
    if (!gain_ok(results)) return false;
    for (results) |r| if (!r.maps_ground()) return false;
    const mv6 = results[2].midpoint.millivolts orelse return false;
    const mv12 = results[3].midpoint.millivolts orelse return false;
    const rail = results[3].high.millivolts orelse return false;
    // Independent stimulus values are nominal 3.3 V and half the rail,
    // from the board supply and equal nominal pulls (datasheet v1.3
    // table 5-3). Leave margin for pull mismatch and ADC loading.
    return rail >= 2900 and rail <= 3600 and mv6 >= 1200 and mv6 <= 2000 and
        mv12 >= 1200 and mv12 <= 2100 and @abs(mv6 - mv12) <= 200;
}

const FactoryReference = struct {
    codes: [4]i32,
    gpio1_delta: i32,

    fn read_fuses() FactoryReference {
        // ESP-IDF v6.1.1 components/efuse/esp32h2/{esp_efuse_table.csv,
        // esp_efuse_rtc_calib.c}: block 2 stores the four ADC1_HI_DOUT
        // readings and channel 0 offset. Read them independently of the HAL.
        const efuse = microzig.chip.peripherals.EFUSE;
        const bit160 = efuse.RD_SYS_PART1_DATA5.read().SYS_DATA_PART1_5;
        const bit192 = efuse.RD_SYS_PART1_DATA6.read().SYS_DATA_PART1_6;
        const bit224 = efuse.RD_SYS_PART1_DATA7.read().SYS_DATA_PART1_7;
        const encoded = [4]u10{
            @truncate((bit160 >> 25) | (bit192 << 7)),
            @truncate(bit192 >> 3),
            @truncate(bit192 >> 13),
            @truncate((bit192 >> 23) | (bit224 << 9)),
        };
        var refs: FactoryReference = .{
            .codes = undefined,
            .gpio1_delta = signed_magnitude(4, @truncate(bit224 >> 1)),
        };
        for (&refs.codes, encoded, [4]i32{ 2900, 2900, 2970, 2900 }) |*code, bits, base|
            code.* = base + signed_magnitude(10, bits);
        return refs;
    }

    fn signed_magnitude(comptime width: comptime_int, bits: @Int(.unsigned, width)) i32 {
        const sign = 1 << (width - 1);
        const magnitude: i32 = bits & (sign - 1);
        return if (bits & sign != 0) -magnitude else magnitude;
    }

    fn predicted_mv(self: FactoryReference, raw: u12, index: usize) i32 {
        // IDF factory input voltages are 750/1000/1500/2800 mV. Use the
        // independently decoded slope on the actual rail sample code.
        // The prediction is the voltage represented by that code at its
        // range, which can clip even though the pad is still at VDD.
        const known_mv = [4]i32{ 750, 1000, 1500, 2800 };
        const delta = self.gpio1_delta * (4 - @as(i32, @intCast(index)));
        const code = std.math.clamp(@as(i32, raw) - delta, 0, 4095);
        return @divTrunc(code * known_mv[index], self.codes[index]);
    }
};

fn verdict(ok: bool) []const u8 {
    return if (ok) "PASS" else "FAIL";
}

pub fn main() void {
    const converter = adc.Adc1.init();
    pin.put(0);
    pin.apply(.{ .output_enable = true });
    var results: [4]SampleError!Result = undefined;
    var complete: [4]Result = undefined;
    var n: usize = 0;
    for (&results, 0..) |*result, i| {
        result.* = if (converter) |*a| run(a, @fromBackingInt(@as(u2, @intCast(i)))) else |err| err;
        if (result.*) |r| {
            complete[n] = r;
            n += 1;
        } else |_| {}
    }
    const probe = if (converter) |a| probe_gain(a) else |err| err;
    pin.put(0);
    pin.apply(.analog);
    const gain = if (probe) |p| p.distinguishes() and gain_ok(complete[0..n]) else |_| false;
    const calibration = calibration_ok(complete[0..n]);
    const factory = FactoryReference.read_fuses();

    while (true) {
        var passed: usize = @as(usize, @intFromBool(gain)) + @intFromBool(calibration);
        for (results, 0..) |result, i| {
            if (result) |r| {
                const pad = r.tracks_pad();
                passed += @intFromBool(pad);
                std.log.info("SELFTEST adc atten{d}_pad_and_selector {s} raw={d}/{d}/{d}/{d} mid_mv={?d}", .{
                    i, verdict(pad), r.low.raw, r.high.raw, r.midpoint.raw, r.low_again.raw, r.midpoint.millivolts,
                });
                const predicted = factory.predicted_mv(r.high.raw, i);
                const curve_ok = if (r.high.millivolts) |mv|
                    pad and @abs(mv - predicted) <= 24
                else
                    false;
                passed += @intFromBool(curve_ok);
                // 24 mV allows the IDF second-step polynomial correction
                // over the possible 12-bit readings and integer rounding.
                std.log.info("SELFTEST adc atten{d}_rail_curve {s} raw={d} mv={?d} predicted_mv={d} tolerance_mv=24", .{
                    i, verdict(curve_ok), r.high.raw, r.high.millivolts, predicted,
                });
            } else |err| {
                std.log.info("SELFTEST adc atten{d}_pad_and_selector FAIL error={s}", .{ i, @errorName(err) });
                std.log.info("SELFTEST adc atten{d}_rail_curve FAIL error={s}", .{ i, @errorName(err) });
            }
        }
        if (probe) |p| {
            std.log.info("SELFTEST adc midpoint_gain {s} fixed_offset_db0_db12_db0={d}/{d}/{d}", .{
                verdict(gain), p.first, p.attenuated, p.last,
            });
        } else |err| {
            std.log.info("SELFTEST adc midpoint_gain FAIL error={s}", .{@errorName(err)});
        }
        std.log.info("SELFTEST adc factory_calibration {s}", .{verdict(calibration)});
        std.log.info("SELFTEST adc DONE pass={d} fail={d}", .{ passed, results.len * 2 + 2 - passed });
        hal.rom.delay_us(1_000_000);
    }
}
