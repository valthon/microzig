/* C6 instruction and data addresses share the same SRAM. */
PROVIDE(__ble_heap_ram_start = ORIGIN(IRAM));
PROVIDE(__ble_heap_ram_end = ORIGIN(DRAM) + LENGTH(DRAM));
