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
  .flash.vendor_strings : { *(.vendor_string) } > IROM
  .flash.text : { __wifi_flash_start = DEFINED(missing_wifi_bounds) ? 0 : .; *(.wifislpiram.*)
    __wifi_flash_end = DEFINED(missing_wifi_bounds) ? 0 : .; *(.text*) } > IROM
  .ram.ieee802154.coex : { KEEP(*(.ram.ieee802154.coex)) } > IRAM
  .ram.ieee802154.const : { KEEP(*(.paired_constant)) } > IRAM
  .ram.text : { KEEP(*(.ram_text.decoded)) KEEP(*(.ram_text)) } > IRAM
  .unexpected : { KEEP(*(.unexpected)) } > IRAM
  .orphan_irom : { KEEP(*(.orphan_irom)) } > IROM
  .data : { KEEP(*(.dram1*)) *(.data*) *(.sdata*) *(.bss*) *(.sbss*) } > IRAM
  /* A fixed address, so a fixture can hold it as a number without a relocation. */
  .data.wifi 0x4080f000 : { KEEP(*(.literal_chain)) } > IRAM
}
