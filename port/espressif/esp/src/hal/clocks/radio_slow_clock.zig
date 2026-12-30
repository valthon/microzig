//! The slow clock that times the Wi-Fi library's modem sleep on ESP32-C3 and ESP32-C6.
const microzig = @import("microzig");
const time = @import("../time.zig");
const clocks = @import("../clocks.zig");
const rc_slow = @import("rc_slow.zig");
const peripherals = microzig.chip.peripherals;

pub const Error = rc_slow.Error;

/// The last measured period in microseconds with 19 fractional bits.
var period: u32 = 0;

const Timer = struct {
    end: microzig.drivers.time.Deadline,

    pub fn expired(self: Timer) bool {
        return self.end.is_reached_by(time.get_time_since_boot());
    }

    /// Spins: the ESP32-C6 can call this with interrupts masked.
    pub fn wait_us(_: Timer, us: u32) void {
        time.sleep_us(us);
    }
};

/// Measure the slow clock against the crystal. Returns the period in microseconds with 19
/// fractional bits. The caller owns TIMG0's calibration counter.
pub fn calibrate() Error!u32 {
    // Also stops the MWDT0 flash-boot protection that leaving reset re-arms.
    @import("../timer.zig").Group.timg0.enable_clock();
    const timer: Timer = .{ .end = .init_relative(time.get_time_since_boot(), .from_ms(100)) };
    period = try rc_slow.measure(peripherals.TIMG0, clocks.xtal_clk_freq, timer);
    return period;
}

/// The measured period in microseconds with 12 fractional bits, for the Wi-Fi library.
pub fn wifi_period() u32 {
    return rc_slow.wifi_period(period);
}
