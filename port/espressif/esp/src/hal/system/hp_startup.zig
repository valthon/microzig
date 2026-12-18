//! Startup operations shared by Espressif HP CLIC cores.
const csr = @import("microzig").cpu.csr;

// ESP-IDF v6.1.1 riscv/rv_utils.h and esp_private/interrupt_clic.h.
pub fn enable_branch_predictor() void {
    csr.Csr(0x7c1, u32).set_raw((1 << 4) | (1 << 5) | (1 << 12));
}

pub fn disable_wfe() void {
    csr.Csr(0x7e1, u32).clear_raw(1 << 4);
}
