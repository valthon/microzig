/* Read the memory regions after the target script has declared them. */
PROVIDE(__ble_heap_ram_start = ORIGIN(IRAM));
PROVIDE(__ble_heap_ram_end = ORIGIN(IRAM) + LENGTH(IRAM));
