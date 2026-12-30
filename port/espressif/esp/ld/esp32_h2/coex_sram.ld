/* A pair image needs more SRAM than ends at the second-stage bootloader's. The
 * loader and the ROM's boot stack are done once the application runs, and
 * ESP-IDF v6.1.1 gives their SRAM to its heap (heap/port/esp32h2/memory_layout.c).
 * Only .bss, the heap and the main stack may be there: the loader must not
 * overwrite itself while it loads the image. The bound is SRAM_SEG_END in
 * esp_system/ld/esp32h2/memory.ld.in. */
ASSERT(ADDR(.data.wifi) + SIZEOF(.data.wifi) <= 0x4083efd0, "ESP32-H2 loaded sections reach the second-stage bootloader's SRAM")
