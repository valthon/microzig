/* A C6 direct-boot fixture with a startup copy after a gap in flash.
 * Negative cases override one symbol each. */
ENTRY(os_memblock_get)
MEMORY
{
  IROM (rx) : ORIGIN = 0x42000000, LENGTH = 0x10000
  IRAM (rwx) : ORIGIN = 0x40800000, LENGTH = 0x10000
}

copy_offset = 0x2000;
PROVIDE(fixture_flash_vma_shift = 0);
PROVIDE(fixture_copy_end = ADDR(.extra_ram) + SIZEOF(.extra_ram));
PROVIDE(fixture_extra_load_shift = 0);

SECTIONS
{
  .flash.rodata (ORIGIN(IROM) + fixture_flash_vma_shift) : AT(0)
    { KEEP(*(.flash.rodata*)) *(.rodata*) *(.srodata*) } > IROM
  .flash.text : AT(ADDR(.flash.text) - ADDR(.flash.rodata)) { *(.text*) } > IROM
  .ram.ble_heap.text : AT(copy_offset) { LONG(1) } > IRAM
  .ram.ble_heap.rodata : AT(copy_offset + 4) { LONG(2) } > IRAM
  .ram_text : AT(copy_offset + ADDR(.ram_text) - ORIGIN(IRAM))
    { KEEP(*(.ram_text)) } > IRAM
  .data : AT(copy_offset + ADDR(.data) - ORIGIN(IRAM))
    { KEEP(*(.dram1*)) *(.data*) *(.sdata*) } > IRAM
  .extra_ram : AT(copy_offset + ADDR(.extra_ram) - ORIGIN(IRAM) + fixture_extra_load_shift)
    { LONG(3) } > IRAM
  .bss (NOLOAD) : { *(.bss*) *(.sbss*) } > IRAM

  microzig_data_load_start = ADDR(.flash.rodata) + copy_offset;
  microzig_data_start = ADDR(.ram.ble_heap.text);
  microzig_data_end = fixture_copy_end;
}
