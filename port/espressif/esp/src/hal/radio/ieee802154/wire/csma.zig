//! IEEE 802.15.4-2020 §§7.4.1–7.4.2 and 7.5.6.4.3.
pub const Csma = struct {
    failures: u16 = 0,
    exponent: u3 = 3,

    pub fn busy(self: *Csma, budget: u8) linksection(".iram1.esp154") bool {
        self.failures += 1;
        self.exponent = @min(self.exponent + 1, 5);
        return self.failures > budget;
    }

    pub fn delay(self: Csma, entropy: u32) linksection(".iram1.esp154") u32 {
        const slots = entropy & ((@as(u32, 1) << self.exponent) - 1);
        return slots * 320;
    }
};
