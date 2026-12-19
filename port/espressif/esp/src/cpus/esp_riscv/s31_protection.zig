//! ESP-IDF v6.1.1 esp_hw_support/port/esp32s31/cpu_region_protect.c.
const p = @import("microzig").chip.peripherals;

const RomLayout = @import("s31_rom_layout.zig").RomLayout;
extern const ets_rom_layout_p: *const RomLayout;
extern const _iram_text_end: u8;
extern const microzig_flash_text_page: u8;

inline fn read_csr(comptime csr: u12) u32 {
    return asm volatile ("csrr %[value], %[csr]"
        : [value] "=r" (-> u32),
        : [csr] "i" (@as(u32, csr)),
        : .{ .memory = true });
}

inline fn write_csr(comptime csr: u12, value: u32) void {
    asm volatile ("csrw %[csr], %[value]"
        :
        : [value] "r" (value),
          [csr] "i" (@as(u32, csr)),
        : .{ .memory = true });
}

const pma = @import("s31_pma.zig");
const pmp = @import("s31_pmp.zig");
const ProtectionCsr = struct {
    pub inline fn read(_: ProtectionCsr, comptime csr: u12) u32 {
        return read_csr(csr);
    }
    pub inline fn write(_: ProtectionCsr, comptime csr: u12, value: u32) void {
        write_csr(csr, value);
    }
};

pub noinline fn init() linksection(".ram_text") void {
    p.LP_APM.FUNC_CTRL.write_raw(0);
    p.HP_APM.FUNC_CTRL.write_raw(0);
    p.HP_MEM_APM.FUNC_CTRL.write_raw(0);

    pma.validate(ProtectionCsr{}) catch @panic("S31 boot PMA locked");
    pmp.validate(ProtectionCsr{}) catch @panic("S31 boot PMP locked");
    const drom = if (ets_rom_layout_p.drom_start) |address| @intFromPtr(address) else 0;
    const regions = pmp.layout(drom, @intFromPtr(&_iram_text_end), @intFromPtr(&microzig_flash_text_page));

    pma.install(ProtectionCsr{});
    pmp.install(ProtectionCsr{}, regions);
    pmp.verify(ProtectionCsr{}, regions) catch |err| switch (err) {
        error.ConfigurationMismatch => @panic("S31 PMP configuration mismatch"),
        error.AddressMismatch => @panic("S31 PMP address mismatch"),
    };
    pma.verify(ProtectionCsr{}) catch @panic("S31 PMA readback mismatch");
}

/// Install only this core's CSR policy. Shared APM stays owned by core 0.
pub noinline fn init_secondary() linksection(".ram_text") error{ BootLocked, ConfigurationMismatch, AddressMismatch, ReadbackMismatch }!void {
    try pma.validate(ProtectionCsr{});
    try pmp.validate(ProtectionCsr{});
    const drom = if (ets_rom_layout_p.drom_start) |address| @intFromPtr(address) else 0;
    const regions = pmp.layout(drom, @intFromPtr(&_iram_text_end), @intFromPtr(&microzig_flash_text_page));
    pma.install(ProtectionCsr{});
    pmp.install(ProtectionCsr{}, regions);
    try pmp.verify(ProtectionCsr{}, regions);
    try pma.verify(ProtectionCsr{});
}
