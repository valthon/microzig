/* A minimal two-region layout for the BLE RAM check's own tests: the section names the
 * ESP image-boot scripts use, a flash region at the ESP flash address and RAM in SRAM. */
ENTRY(os_memblock_get)
MEMORY
{
  IROM (rx) : ORIGIN = 0x42000000, LENGTH = 0x10000
  IRAM (rwx) : ORIGIN = 0x40800000, LENGTH = 0x10000
}
SECTIONS
{
  .flash.rodata : { KEEP(*(.flash.rodata*)) *(.rodata*) *(.srodata*) } > IROM
  .flash.text : { *(.text*) } > IROM
  .ram.text : { KEEP(*(.ram_text)) } > IRAM
  .data : { KEEP(*(.dram1*)) *(.data*) *(.sdata*) *(.bss*) *(.sbss*) } > IRAM
}
