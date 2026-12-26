const microzig = @import("microzig");
const otp = microzig.chip.peripherals.OTP4_FUSES;

pub const USB_Pads = struct { transn: u5, transp: u5, trim: u3 };
pub const ADC = struct { linearity: u8, bias: u3 };

pub fn dfll_coarse() u6 {
    const raw = otp.OTP4_WORD_1.read().DFLL48M_COARSE_CAL;
    return if (raw == 0x3f) 31 else raw;
}

pub fn usb_pads() USB_Pads {
    const raw = otp.OTP4_WORD_1.read();
    return .{
        .transn = if (raw.USB_TRANSN == 0x1f) 5 else raw.USB_TRANSN,
        .transp = if (raw.USB_TRANSP == 0x1f) 29 else raw.USB_TRANSP,
        .trim = if (raw.USB_TRIM == 7) 3 else raw.USB_TRIM,
    };
}

/// DS 10.3.2. ADC linearity spans two words in the calibration row.
pub fn adc() ADC {
    const raw = otp.OTP4_WORD_1.read();
    return .{
        .linearity = (@as(u8, raw.ADC_LINEARITY_1) << 5) | otp.OTP4_WORD_0.read().ADC_LINEARITY_0,
        .bias = raw.ADC_BIASCAL,
    };
}

/// DS 10.3.3. The complete four-word value identifies the part.
pub fn serial_number() [4]u32 {
    const serial = microzig.chip.peripherals.SERIAL_NUMBER;
    return .{ serial.WORD0, serial.WORD1, serial.WORD2, serial.WORD3 };
}
