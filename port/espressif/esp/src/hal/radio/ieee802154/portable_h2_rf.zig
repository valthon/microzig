//! ESP32-H2 RF lease and frame DMA access. Hardware supplies the MMIO and blob calls.
pub const tee_mode = 0;

// ESP-IDF v6.1.1 esp_hal_security/include/hal/apm_types.h:APM_MASTER_MODEM
// and soc/esp32h2/register/soc/tee_reg.h:TEE_M4_MODE. IDF opens the APM
// paths in bootloader_init_mem at app startup. Keep that policy intact
// here and select TEE only for the exclusive modem lease.
inline fn swap_modem_dma_mode(reg: anytype, mode: u2) u2 {
    var fields = reg.read();
    const previous = fields.M4_MODE;
    fields.M4_MODE = mode;
    reg.write(fields);
    return previous;
}

pub const Lease = struct {
    calibrated: bool = false,
    previous_dma_mode: u2 = 0,

    pub fn start(self: *Lease, hardware: anytype) error{HardwareFault}!i8 {
        const mode = &hardware.peripherals().TEE.M4_MODE_CTRL;
        self.previous_dma_mode = swap_modem_dma_mode(mode, tee_mode);
        errdefer _ = swap_modem_dma_mode(mode, self.previous_dma_mode);
        if (mode.read().M4_MODE != tee_mode) return error.HardwareFault;

        hardware.set_clocks(true);
        errdefer hardware.set_clocks(false);
        if (self.calibrated) {
            hardware.wake();
        } else {
            hardware.reset_modem();
            try hardware.calibrate();
            self.calibrated = true;
            hardware.print_version();
        }
        hardware.init_baseband();
        hardware.reset_mac();
        return hardware.rssi_compensation();
    }

    pub fn stop(self: *const Lease, hardware: anytype) void {
        hardware.close_rf();
        hardware.set_clocks(false);
        _ = swap_modem_dma_mode(&hardware.peripherals().TEE.M4_MODE_CTRL, self.previous_dma_mode);
    }
};
