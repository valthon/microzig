/* ESP-IDF v6.1.1 esp32c6.rom.ld and esp32c6.rom.api.ld. */
software_reset = 0x40000090;
software_reset_cpu = 0x40000094;
PROVIDE ( esp_rom_software_reset_system = software_reset );
PROVIDE ( esp_rom_software_reset_cpu    = software_reset_cpu );
