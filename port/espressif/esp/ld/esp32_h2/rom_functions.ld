/* ESP-IDF v6.1.1 components/esp_rom/esp32h2/ld/esp32h2.rom.ld. */
PROVIDE(ets_delay_us = 0x40000040);
PROVIDE(ets_get_cpu_frequency = 0x40000044);
PROVIDE(ets_update_cpu_frequency = 0x40000048);
PROVIDE(esp_rom_software_reset_system = 0x40000090);

/* ESP-IDF v6.1.1 components/esp_rom/esp32h2/ld/esp32h2.rom.version.ld. */
PROVIDE(_rom_chip_id = 0x40000010);

/* ESP-IDF v6.1.1 esp32h2.rom.ld and esp32h2.rom.api.ld. */
PROVIDE(esp_rom_spiflash_erase_sector = 0x4000013c);
PROVIDE(esp_rom_spiflash_write = 0x40000144);
PROVIDE(esp_rom_spiflash_read = 0x40000148);
PROVIDE(esp_rom_spiflash_unlock = 0x4000014c);
PROVIDE(esp_rom_spiflash_config_param = 0x40000158);
PROVIDE(esp_rom_spiflash_attach = 0x400001d4);
PROVIDE(rom_spiflash_legacy_data = 0x4084ffec);
PROVIDE(Cache_Invalidate_ICache_All = 0x40000620);
PROVIDE(Cache_Suspend_ICache = 0x4000066c);
PROVIDE(Cache_Resume_ICache = 0x40000670);

/* BLE controller helpers from ESP-IDF v6.1.1 esp32h2.rom*.ld. */
PROVIDE(strcmp = 0x400004b8);
PROVIDE(strncmp = 0x400004bc);
PROVIDE(abs = 0x40000570);
PROVIDE(ets_printf = 0x40000028);
PROVIDE(rom_gpio_matrix_out = 0x400006a8);
PROVIDE(esp_rom_gpio_connect_out_signal = rom_gpio_matrix_out);
