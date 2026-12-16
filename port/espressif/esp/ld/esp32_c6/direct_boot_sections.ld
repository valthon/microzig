SECTIONS
{
  .text ORIGIN(IROM) : AT(0)
  {
    _irom_start = .;
    KEEP(*(microzig_flash_start))
    *(.text*)
    /* ESP-IDF linker_esp_ble_controller.lf: without BT_LE_CTRL_ADV_FAST_TX_EN the
     * controller's advertising fast-path code runs from flash. */
    *(.adv_fast_execute_code_iram1 .adv_fast_execute_code_iram1.*)
    *(.eh_frame*)

    /* Keep the rodata flash offset and mapped address aligned to its inputs,
     * including inputs whose alignment exceeds the minimum text padding. */
    . = ALIGN(MAX(8, ALIGNOF(.rodata)));
  } > IROM

  _irom_size = . - _irom_start;

  _drom_start = ORIGIN(DROM) + _irom_size;
  .rodata _drom_start : AT(_irom_size)
  {
    *(.rodata*)
    *(.srodata*)

    /* wifi rodata */
    *(.rodata_wlog_*.*)
  } > DROM

  _drom_size = . - _drom_start;

  PROVIDE(_ble_heap_size = 0);
  .ram_text (ORIGIN(IRAM) + _ble_heap_size) : AT(_irom_size + _drom_size + _ble_heap_size)
  {
    . = ALIGN(16);
    microzig_ram_text_start = .;
    KEEP(*(.ram_text))
    KEEP(*(.ram_vectors))

    . = ALIGN(16);
    /* wifi rwtext */
    *(.wifi0iram  .wifi0iram.*)
    *(.wifirxiram  .wifirxiram.*)
    *(.wifislprxiram  .wifislprxiram.*)
    *(.wifislpiram  .wifislpiram.*)
    *(.phyiram  .phyiram.*)
    *(.iram1  .iram1.*)
    /* linker_esp_ble_controller.lf: high_perf_iram_text -> iram0_text. */
    *(.high_perf_code_iram1 .high_perf_code_iram1.*)
    *(.wifiextrairam.* )
    *(.coexiram.* )

    . = ALIGN(16);
    microzig_ram_text_end = .;
  } > IRAM

  _iram_size = _ble_heap_size + SIZEOF(.ram_text);

  _dram_start = ORIGIN(DRAM) + _iram_size;
  .data _dram_start : AT(_irom_size + _drom_size + _iram_size)
  {
    . = ALIGN(16);
    /* The startup copy begins at the first RAM byte, including any BLE sections. */
    microzig_data_start = . - _iram_size;
    *(.sdata*)
    *(.data*)

    /* wifi data */
    *(.dram1*)

    . = ALIGN(16);
    microzig_data_end = .;
  } > DRAM

  .bss (NOLOAD) :
  {
    . = ALIGN(16);
    microzig_bss_start = .;
    *(.sbss*)
    *(.bss*)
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

  microzig_data_load_start = ORIGIN(DROM) + _irom_size + _drom_size;
  PROVIDE(__global_pointer$ = microzig_data_start + 0x800);
}
