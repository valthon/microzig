//! Metadata calibration shared by the receive and probing paths.
pub inline fn rssi(comptime is_h2: bool, raw: i8, offset: i8) i8 {
    return if (is_h2) raw +| offset else raw;
}

pub fn sensitivity(comptime is_h2: bool) i8 {
    // H2 datasheet §6.2.2 and C6 §6.3.2.
    return if (is_h2) -102 else -104;
}
