/* ESP-IDF v6.1.1 esp_system/ld/esp32s31/memory.ld.in.
 * Flash shares one VMA window for code and constants. The IDF loader
 * places initialized RAM segments before jumping to _start.
 */
SECTIONS
{
  .flash_rodata_offset (NOLOAD) : { . += 0x20; } > IROM
  .flash.appdesc : ALIGN(16)
  {
    KEEP(*(.app_desc))
    /* IDF ld.flash.sections: no gap before rodata, even for over-aligned input. */
    . = ALIGN(ALIGNOF(.flash.rodata));
  } > IROM
  .flash.rodata : ALIGN(16) { *(.rodata* .srodata*) } > IROM
  ASSERT(ADDR(.flash.appdesc) + SIZEOF(.flash.appdesc) == ADDR(.flash.rodata), "flash appdesc and rodata must be contiguous")

  /* Leave the same segment-header offset within the next 64-KiB MMU page. */
  .flash_text_offset (NOLOAD) : ALIGN(0x10000)
  {
    microzig_flash_text_page = .;
    . += 0x20;
  } > IROM
  .flash.text :
  {
    KEEP(*(microzig_flash_start))
    *(.text*)
    . += 16;
  } > IROM

  .ram.text : ALIGN(64)
  {
    KEEP(*(.ram_text))
    KEEP(*(.ram_vectors))
    . = ALIGN(128);
    _iram_text_end = .;
  } > IRAM

  .data : ALIGN(16)
  {
    microzig_data_start = .;
    *(.sdata* .data*)
    . = ALIGN(16);
    microzig_data_end = .;
  } > IRAM

  .bss (NOLOAD) : ALIGN(16)
  {
    microzig_bss_start = .;
    *(.sbss* .bss*)
    . = ALIGN(16);
    microzig_bss_end = .;
  } > IRAM

  .heap (NOLOAD) :
  {
    microzig_heap_start = .;
    . = ORIGIN(IRAM) + LENGTH(IRAM);
    microzig_heap_end = .;
  } > IRAM

  microzig_reclaimed_ram_start = ORIGIN(IRAM) + LENGTH(IRAM);
  microzig_reclaimed_ram_end = 0x2F07AFB0;

  /* ESP-IDF v6.1.1 esp32s31.rom.ld. */
  PROVIDE(ets_rom_layout_p = 0x2F84FFFC);
  PROVIDE(esp_rom_spi_cmd_config = 0x2F80011C);
  PROVIDE(esp_rom_spi_cmd_start = 0x2F800120);
  PROVIDE(esp_rom_spi_set_op_mode = 0x2F800124);

  ASSERT(microzig_heap_end >= microzig_heap_start + 12K, "ESP HP image requires at least 12 KiB for the boot stack")
  PROVIDE(__global_pointer$ = microzig_data_start + 0x800);
}

/* ESP-IDF v6.1.1 esp32s31.rom.ld:57. */
PROVIDE(ets_set_appcpu_boot_addr = 0x2f8000a8);
