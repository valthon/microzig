const extmem = @import("microzig").chip.peripherals.EXTMEM;

pub inline fn cache_off() bool {
    // ESP-IDF v6.1.1 hal/{esp32c6,esp32h2}/include/hal/cache_ll.h uses
    // ROM Cache_Disable_ICache and Cache_Suspend_ICache. Both set both
    // CACHE_L1_CACHE_SHUT_BUS bits (confirmed in the rev0 ROM ELFs).
    // The SoC extmem_reg.h also defines the independent bypass, instruction
    // bus shut, and freeze controls.
    const bus = extmem.L1_CACHE_CTRL.read();
    const instruction = extmem.L1_ICACHE_CTRL.read();
    const bypass = extmem.L1_BYPASS_CACHE_CONF.read();
    return bus.L1_CACHE_SHUT_BUS0 != 0 or bus.L1_CACHE_SHUT_BUS1 != 0 or
        instruction.L1_ICACHE_SHUT_IBUS0 != 0 or bypass.BYPASS_L1_ICACHE0_EN != 0 or
        bypass.BYPASS_L1_DCACHE_EN != 0 or extmem.L1_CACHE_FREEZE_CTRL.read().L1_CACHE_FREEZE_EN != 0;
}
