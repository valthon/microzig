//! ADC1 access in images that also borrow the SAR for RNG entropy.
const microzig = @import("microzig");
const adc = @import("esp32_c6.zig");
const rng = @import("../rng.zig");

pub const Channel = adc.Channel;
pub const Attenuation = adc.Attenuation;
pub const BitWidth = adc.BitWidth;
pub const Config = adc.Config;
pub const Sample = adc.Sample;
pub const Error = adc.Error || error{Busy};
/// One `init` at a time, so that a failed one releases only its own reservation.
var initializing = false;
const ReadError = (@import("../analog/esp32_c6.zig").Error || error{Busy});

pub const Adc1 = struct {
    calibration: @FieldType(adc.Adc1, "calibration"),
    offset_codes: @FieldType(adc.Adc1, "offset_codes"),

    pub fn init() Error!Adc1 {
        const reserved = reserve: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (rng.sar_entropy_active() or initializing) return error.Busy;
            initializing = true;
            break :reserve rng.reserve_sar_for_adc();
        };
        var failed = true;
        defer {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            initializing = false;
            if (failed and reserved) rng.release_sar_from_adc();
        }
        const instance = if (@import("builtin").is_test and @hasDecl(microzig, "sar_test"))
            try microzig.sar_test.init_adc(adc.Adc1)
        else
            try adc.Adc1.init();
        failed = false;
        return .{ .calibration = instance.calibration, .offset_codes = instance.offset_codes };
    }

    pub fn read(self: *const Adc1, channel: Channel, config: Config) ReadError!Sample {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (rng.sar_entropy_active()) return error.Busy;
        const instance: adc.Adc1 = .{ .calibration = self.calibration, .offset_codes = self.offset_codes };
        return instance.read(channel, config);
    }
};
