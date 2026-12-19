//! ESP-IDF v6.1.1 esp_rom/esp32s31/include/esp32s31/rom/rom_layout.h.
//! Fields enabled by the S31 ROM feature defines, in C ABI order.
const std = @import("std");

pub const RomLayout = extern struct {
    dram0_stack_shared_mem_start: ?*const anyopaque,
    dram0_rtos_reserved_start: ?*const anyopaque,
    stack_sentry: ?*const anyopaque,
    stack: ?*const anyopaque,
    stack_sentry_app: ?*const anyopaque,
    stack_app: ?*const anyopaque,
    dram_start_phyrom: ?*const anyopaque,
    dram_end_phyrom: ?*const anyopaque,
    dram_start_net80211: ?*const anyopaque,
    dram_end_net80211: ?*const anyopaque,
    data_start_interface_net80211: ?*const anyopaque,
    data_end_interface_net80211: ?*const anyopaque,
    bss_start_interface_net80211: ?*const anyopaque,
    bss_end_interface_net80211: ?*const anyopaque,
    dram_start_pp: ?*const anyopaque,
    dram_end_pp: ?*const anyopaque,
    data_start_interface_pp: ?*const anyopaque,
    data_end_interface_pp: ?*const anyopaque,
    bss_start_interface_pp: ?*const anyopaque,
    bss_end_interface_pp: ?*const anyopaque,
    dram_start_coexist: ?*const anyopaque,
    dram_end_coexist: ?*const anyopaque,
    data_start_interface_coexist: ?*const anyopaque,
    data_end_interface_coexist: ?*const anyopaque,
    bss_start_interface_coexist: ?*const anyopaque,
    bss_end_interface_coexist: ?*const anyopaque,
    dram_start_usb_dwcotg_rom: ?*const anyopaque,
    dram_end_usb_dwcotg_rom: ?*const anyopaque,
    dram_start_uart_rom: ?*const anyopaque,
    dram_end_uart_rom: ?*const anyopaque,
    eh_frame_vaddr_rom: ?*const anyopaque,
    eh_frame_hdr_vaddr_rom: ?*const anyopaque,
    drom_start: ?*const anyopaque,
};

test "S31 ROM layout offsets used by the port" {
    const slot = @sizeOf(?*const anyopaque);
    try std.testing.expectEqual(32 * slot, @offsetOf(RomLayout, "drom_start"));
    try std.testing.expectEqual(33 * slot, @sizeOf(RomLayout));
}
