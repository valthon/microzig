const microzig = @import("microzig");
const rom = @import("../rom.zig");
const spi0 = microzig.chip.peripherals.SPI0;
const spi = microzig.chip.peripherals.SPI1;
const sector_size = @import("../flash.zig").sector_size;

pub const Operation = enum { read, write, erase };

// ESP-IDF v6.1.1 esp_rom/include/esp_rom_spiflash.h, legacy data prefix.
const LegacyData = extern struct {
    chip: rom.FlashChip,
    dummy_len_plus: [3]u8,
};

pub noinline fn probe(attach: bool, raw: *u32) linksection(".ram_text") u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!wait_spi1_idle()) return 2;
    const autoload = rom.functions.Cache_Suspend_ICache();
    defer rom.functions.Cache_Resume_ICache(autoload);

    // ESP-IDF v6.1.1 bootloader_flash_config_esp32h2.c uses fixed MSPI pins.
    if (attach) {
        rom.functions.esp_rom_spiflash_attach(0, false);
        const rc = complete(0);
        if (rc != 0) return rc;
    }

    // ESP-IDF v6.1.1 bootloader_flash.c bootloader_read_flash_id uses RDID.
    return complete(read_command(0x9f, 24, raw));
}

pub noinline fn configure(id: u32, size: u32) linksection(".ram_text") u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!wait_spi1_idle()) return 2;
    const autoload = rom.functions.Cache_Suspend_ICache();
    defer rom.functions.Cache_Resume_ICache(autoload);

    // ESP-IDF v6.1.1 bootloader_flash_config_esp32h2.c, update_flash_config.
    const rc = rom.functions.esp_rom_spiflash_config_param(id, size, 0x10000, sector_size, 256, 0xffff);
    return complete(rc);
}

pub noinline fn transaction(op: Operation, address: u32, words: *[64]u32, len: i32) linksection(".ram_text") u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!wait_spi1_idle()) return 2;
    const autoload = rom.functions.Cache_Suspend_ICache();
    defer rom.functions.Cache_Resume_ICache(autoload);

    // ESP-IDF v6.1.1 esp_rom_spiflash.h documents status and timeout
    // returns. Keep the cache suspended through recovery, including unlock,
    // which can write status register protection bits.
    if (op == .read)
        return complete(rom.functions.esp_rom_spiflash_read(address, words, len));

    // Invalidate even after a failed program or erase which may have
    // changed bytes. This runs only after the flash is safe to access.
    const unlock = complete(rom.functions.esp_rom_spiflash_unlock());
    if (unlock != 0) return unlock;
    const rc = if (op == .write)
        rom.functions.esp_rom_spiflash_write(address, words, len)
    else
        rom.functions.esp_rom_spiflash_erase_sector(address / sector_size);
    const result = complete(rc);
    rom.functions.Cache_Invalidate_ICache_All();
    return result;
}

// Recovery stays in RAM/ROM while XIP is suspended. Keep the shared path
// out of line so it is emitted once in RAM text.
noinline fn complete(rc: u32) linksection(".ram_text") u32 {
    var result = rc;
    if (!wait_mspi_idle()) {
        quiesce();
        if (rc == 0) result = 2;
    }
    // MSPI can be idle while NOR program/erase is still in progress. Match
    // ESP-IDF v6.1.1 spi_flash/memspi_host_driver.c's common RDSR command
    // and spi_flash_defs.h's SR_WIP bit. The generic sector erase budget
    // is 600 ms (spi_flash_chip_generic.c).
    for (0..600) |_| {
        var status: u32 = undefined;
        if (read_command(0x05, 8, &status) != 0)
            rom.functions.esp_rom_software_reset_system();
        // SPI1 can also be idle with WIP clear during a suspended
        // operation. ESP-IDF v6.1.1 spimem_flash_ll_sus_status reads
        // FLASH_SUS independently of the command FSM and NOR WIP.
        if (status & 1 == 0 and spi.SPI_MEM_SUS_STATUS.read().SPI_MEM_FLASH_SUS == 0)
            return result;
        rom.functions.ets_delay_us(1_000);
    }
    rom.functions.esp_rom_software_reset_system();
}

inline fn read_command(comptime opcode: u8, comptime bits: u10, raw: *u32) u32 {
    // ESP-IDF v6.1.1 bootloader_flash.c bootloader_flash_execute_command_common
    // uses the SPI1 user command with the ROM descriptor's read-dummy timing.
    // Register fields follow soc/esp32h2/register/soc/spi_mem_reg.h.
    const legacy: *const LegacyData = @ptrCast(rom.functions.rom_spiflash_legacy_data);
    const dummy = legacy.dummy_len_plus[1];
    if (dummy > 64) return 1;
    const ctrl = spi.SPI_MEM_CTRL.read();
    const user = spi.SPI_MEM_USER.read();
    const user1 = spi.SPI_MEM_USER1.read();
    const user2 = spi.SPI_MEM_USER2.read();
    const miso = spi.SPI_MEM_MISO_DLEN.read();
    defer {
        spi.SPI_MEM_CTRL.write(ctrl);
        spi.SPI_MEM_USER.write(user);
        spi.SPI_MEM_USER1.write(user1);
        spi.SPI_MEM_USER2.write(user2);
        spi.SPI_MEM_MISO_DLEN.write(miso);
    }
    spi.SPI_MEM_CTRL.write_raw(0);
    spi.SPI_MEM_CTRL.modify(.{ .SPI_MEM_WP = 1 });
    spi.SPI_MEM_USER.modify(.{
        .SPI_MEM_USR_COMMAND = 1,
        .SPI_MEM_USR_ADDR = 0,
        .SPI_MEM_USR_DUMMY = @intFromBool(dummy != 0),
        .SPI_MEM_USR_MOSI = 0,
        .SPI_MEM_USR_MISO = 1,
        .SPI_MEM_USR_MISO_HIGHPART = 0,
    });
    if (dummy != 0) spi.SPI_MEM_USER1.modify(.{ .SPI_MEM_USR_DUMMY_CYCLELEN = @as(u6, @intCast(dummy - 1)) });
    spi.SPI_MEM_USER2.write(.{ .SPI_MEM_USR_COMMAND_BITLEN = 7, .SPI_MEM_USR_COMMAND_VALUE = opcode });
    spi.SPI_MEM_MISO_DLEN.write(.{ .SPI_MEM_USR_MISO_DBITLEN = bits - 1 });
    // A dropped RDSR command must never leave a stale ready bit.
    spi.SPI_MEM_W0.write(.{ .SPI_MEM_BUF0 = 0xffff_ffff });
    spi.SPI_MEM_CMD.write(.{ .SPI_MEM_USR = 1 });
    if (!wait_mspi_idle()) {
        quiesce();
        return 2;
    }
    raw.* = spi.SPI_MEM_W0.read().SPI_MEM_BUF0 & ((@as(u32, 1) << @as(u5, @intCast(bits))) - 1);
    return 0;
}

inline fn wait_spi1_idle() bool {
    for (0..1_000_000) |_| {
        if (spi.SPI_MEM_CMD.raw == 0) return true;
    }
    return false;
}

inline fn wait_mspi_idle() bool {
    for (0..1_000_000) |_| {
        // ESP-IDF v6.1.1 spimem_flash_ll.h: cmd_is_done and host_idle.
        if (spi.SPI_MEM_CMD.raw == 0 and spi0.SPI_MEM_CMD.read().SPI_MEM_MST_ST == 0) return true;
    }
    return false;
}

// ESP-IDF v6.1.1 esp_hal_mspi/esp32h2/include/hal/spimem_flash_ll.h
// resets the MSPI state machines with a synchronized pulse on both ports.
noinline fn quiesce() linksection(".ram_text") void {
    spi.SPI_MEM_CTRL2.modify(.{ .SPI_MEM_SYNC_RESET = 0 });
    spi0.SPI_MEM_CTRL2.modify(.{ .SPI_MEM_SYNC_RESET = 0 });
    spi.SPI_MEM_CTRL2.modify(.{ .SPI_MEM_SYNC_RESET = 1 });
    spi0.SPI_MEM_CTRL2.modify(.{ .SPI_MEM_SYNC_RESET = 1 });
    spi.SPI_MEM_CTRL2.modify(.{ .SPI_MEM_SYNC_RESET = 0 });
    spi0.SPI_MEM_CTRL2.modify(.{ .SPI_MEM_SYNC_RESET = 0 });
    if (!wait_mspi_idle()) rom.functions.esp_rom_software_reset_system();
}
