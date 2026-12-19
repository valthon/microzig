/* ESP-IDF v6.1.1 esp_system/ld/esp32p4/memory.ld.in.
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
  .flash_text_offset (NOLOAD) : ALIGN(0x10000) { . += 0x20; } > IROM
  .flash.text :
  {
    KEEP(*(microzig_flash_start))
    *(.text*)
    . += 16;
  } > IROM

  /* Entry code and its snapshot must survive every supported L2 size.
   * Keep them outside the maximum cache allocation and below the loader. */
  .boot : ALIGN(16)
  {
    KEEP(*(.boot.text))
    KEEP(*(.boot.data))
  } > BOOT_RAM

  .ram.text : ALIGN(64)
  {
    KEEP(*(.ram_text))
    KEEP(*(.ram_vectors))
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

  ASSERT(microzig_heap_end >= microzig_heap_start + 12K, "ESP HP image requires at least 12 KiB for the boot stack")
  PROVIDE(__global_pointer$ = microzig_data_start + 0x800);
}
