SECTIONS
{
  .ram_text ORIGIN(IRAM) : AT(0)
  {
    microzig_ram_text_start = .;

    KEEP(*(microzig_ram_start))
    *(.text*)
    KEEP(*(.ram_text))
    KEEP(*(.ram_vectors))

    /* wifi rwtext */
    *(.wifi0iram  .wifi0iram.*)
    *(.wifirxiram  .wifirxiram.*)
    *(.wifislprxiram  .wifislprxiram.*)
    *(.wifislpiram  .wifislpiram.*)
    *(.phyiram  .phyiram.*)
    *(.iram1  .iram1.*)
    /* linker_esp_ble_controller.lf: high_perf_iram_text -> iram0_text. */
    *(.high_perf_code_iram1 .high_perf_code_iram1.*)
    /* No flash: the advertising fast path stays in RAM. */
    *(.adv_fast_execute_code_iram1 .adv_fast_execute_code_iram1.*)
    *(.wifiextrairam.* )
    *(.coexiram.* )
  } > IRAM

  . = ALIGN(16);
  _iram_size = . - microzig_ram_text_start;

  _dram_start = ORIGIN(DRAM) + _iram_size;
  .data _dram_start : AT(_iram_size)
  {
    . = ALIGN(16);
    microzig_data_start = .;
    *(.srodata*)
    *(.sdata*)
    *(.rodata*)
    *(.data*)

    /* wifi rodata */
    *(.rodata_wlog_*.*)

    /* wifi data */
    *(.dram1 .dram1.*)
  } > DRAM

  .bss (NOLOAD) :
  {
    . = ALIGN(16);
    microzig_bss_start = .;
    *(.bss*)
    *(.sbss*)
    . = ALIGN(16);
    microzig_bss_end = .;
  } > DRAM

  .heap (NOLOAD) :
  {
    microzig_heap_start = .;
    . = ORIGIN(DRAM) + LENGTH(DRAM);
    microzig_heap_end   = .;
  } > DRAM

  /* The HP boot stack descends from microzig_heap_end. Leave room above static RAM. */
  ASSERT(microzig_heap_end >= microzig_heap_start + 12K, "ESP HP image requires at least 12 KiB for the boot stack")

  PROVIDE(__global_pointer$ = microzig_data_start + 0x800);
}
